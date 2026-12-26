# AGENTS.md

Thousands of developers at Vercel and beyond use fx. Design and test changes for the range of environments and workflows fx supports, not just one person's setup.

Read [RULES.md](RULES.md) first. It takes precedence. Cite the relevant rule IDs in plans, reviews, and pull requests. Only @fazxes can request changes to that file. Never mark a PR that changes it ready or merge it (R0.1).

Read the instructions that apply to your change:

* [tests/AGENTS.md](tests/AGENTS.md) for E2E, evals, fuzzing, or models. [sdk/AGENTS.md](sdk/AGENTS.md) for `sdk/` or any libfx entry point.
* [Zig](.fx/skills/zig/SKILL.md) for Zig changes, [CLI shape](.fx/skills/fx-cli-shape/SKILL.md) for commands, flags, settings, environment variables, output fields, or exit codes, and [technical writing](.fx/skills/technical-writer/SKILL.md) for prose. Repository rules take precedence over skills.
* If you use the [fx development skills](https://github.com/fazxes/fxstack), start with `factory`.

## What we are building

We are building a coding agent harness. The model provides intelligence. fx gives it the tools, context, feedback, and execution environment to complete work reliably.

The goal is to make the agent more capable and independent while keeping the user in control.

Evaluate every change against these principles:

* **Feedback loop:** Give the model accurate, actionable feedback about what happened, what failed, and what it can do next.
* **Automatic recovery:** Recover from failures without human intervention when safe. Never retry blindly or repeat an action with an unknown outcome.
* **Durability:** Preserve progress, decisions, and user input across interruptions, crashes, restarts, and context compaction.
* **Self-correction:** Give the agent enough evidence to recognize mistakes, verify its work, and change its approach.
* **Efficiency:** Minimize unnecessary model calls, tokens, latency, memory use, and repeated work.
* **User control:** Let users interrupt, redirect, inspect, and resume work at any point.
* **Model independence:** Design for different models and providers. Do not depend on one model's strengths to compensate for weaknesses in the harness.

Before implementing a change, ask:

**Does this improve the agent's ability to understand, act, observe, recover, and complete the task?**

Test the entire loop, not just the individual component. A component can work correctly while the overall agent experience gets worse.

## Map every path first

For every change, map the affected paths before diagnosing, proposing a solution, or editing. One failing path establishes a symptom, not the scope. For documentation and tooling, map the readers, references, and checks that depend on the change.

1. Write the user's goal in one sentence. What must be true on every path? Separate verified constraints from assumptions. Ask why each constraint exists. Current behavior alone is not a requirement (R6.6).
2. Start with the [ownership map](#ownership-map). Find every entry point, caller, and independent implementation. For a new feature, include the paths it must support.
3. For runtime changes, trace each path from input through the owner to the visible result and saved state. Check the TUI, CLI and `fx ask` (text and JSON), ACP, MCP, SDK, native and browser hosts, subagents, and background work. Follow alternate routes such as errors, cancellation, retries, and resume. Imports and tests alone don't prove a path runs.
4. Record one row per distinct path: `entry point → owner → outcome | path:line | expected vs. observed | verification`. Note where paths converge or diverge. Explain exclusions and investigate unknowns before drawing a conclusion.

### Base decisions on evidence

Record the revision and the evidence behind each decision. For new behavior, verify requirements and platform constraints. For a suspected cause, run the smallest check that distinguishes it from other explanations. If you can't, report the uncertainty.

For bugs, reproduce the symptom. Trace the wrong result back to the first step where correct input produces incorrect output. Check the input's source and saved state, then follow the error forward to every consumer. Look for the same faulty decision under other names.

Compare failing and working cases using tests, measurements, or logs. For detailed traces, set `FX_TRACE_LOG` and restrict `FX_TRACE_SCOPES`. Check timing bugs without tracing too. Timestamps alone don't prove cause. Never drop user input silently. Preserve it or notify the user, and trace the kind, size, and reason without the contents (R3.8).

### Design from first principles

What is the simplest design that meets the goal and constraints if nothing exists yet? Compare it with every mapped path. Keep what fits. For each gap, explain what must change, why, and at what cost. A small fix can be enough. Reject a patch that hides one symptom but leaves the same failure on another path (R6.3, R6.6).

If a product decision remains open, explain the tradeoffs and ask the user before implementing it.

### Adding a Feature

Before coding, answer these questions (R1.4, R6.1):

* Which module owns the behavior? What typed contract do the affected clients share?
* Does the feature need persistence, text and JSON output, or a change to an existing format?
* Which docs and tests change with it? Which PGSO classification fits the E2E scenario?

Get approval before adding dependencies outside the Zig standard library.

### Choose checks from the path map

| Risk | Evidence to collect |
| --- | --- |
| Shared behavior | A regression test for the failing path and a case where existing behavior must stay unchanged. Check both sides of a changed limit. |
| Interrupted work | Interrupt a test session before and after a save. Resume on each affected host. Check for lost input, repeated actions, and stale state, including data saved before the fix (R3.3 to R3.6). |
| Concurrency | Exercise cancellation and competing events in both orders. Use the [TLA+ models](#tla-models) for state transitions and [ThreadSanitizer](CONTRIBUTING.md#find-data-races) for shared-memory races. |
| Performance or size | Record a baseline before editing. Repeat the same workload with the same target and build options. Report the measured difference, including any cost in memory or binary size. |

### Make the change

* Write and run a regression test before fixing a bug. Confirm it fails for the reported reason. If it already passes, check the revision, input, and test coverage before editing. For a feature, include tests in the same change (R7.1).
* Define each rule, default, and limit once in its owning module. Use its API instead of copying values into clients. Widen a shared helper only if the new behavior fits every caller. Otherwise keep the exception local (R1.8, R6.5).
* Keep one behavior per PR. For a structural change, show the architecture before and after in Mermaid (R8.2, R8.3).

#### Network and retry invariants

* Retries are not free: never assume an offline retry has zero cost. Bound memory, disk writes, and pending connections.
* Never use the wall clock (`.real`) for timeouts, deadlines, or connection pool TTLs. Use `.boot` so sleep counts, and keep `.real` only for timestamps and X.509 certificate validity.
* Give every outbound HTTP call a connect deadline and a cancellation or socket watch.
* Never run a retry `while` loop without a per-attempt arena reset or bounded allocation cleanup.

## Build and test

Run commands from the repository root unless noted. Use the Zig version pinned in `.github/workflows/pr.yml`. `build.zig.zon` declares the minimum. Use Bun for the TypeScript test suites.

| Task | Command |
| --- | --- |
| Build the local binary | `zig build` |
| Rebuild quickly while iterating, on a Mac | `python3 -m scripts.quick_build --once` |
| Run matching fx unit tests | `zig build test-fx -Dtest-filter='project instruction file cap' --summary all` |
| Run session storage tests | `zig build test-session-manager` with ordinary file permissions. These tests expect writes to read-only files to fail. |
| Run all Zig unit tests | `zig build test` |
| Check formatting | `zig fmt --check src/` |
| Run one CLI E2E file after building | `cd tests/e2e && bun install && FX_SOUND=0 bun test cli.test.ts` |
| Check public files for private identifiers | `./scripts/check-public-surface.sh` |

The quick build is for looking at a change while you iterate. It puts an Intel Debug build without debug info or trace logs at `zig-out/bin/fx`, where E2E tests and later checks would pick it up. Run `zig build` before you run tests, trace, measure, or declare work ready. Leave off `--once` to rebuild on each save.

Use a distinctive test name in the filter and confirm the intended tests ran. Prefer `test-fx` for focused checks. `zig build test` also runs suites that ignore this filter, including the session manager.

## Declaring Work Ready

* Repeat the checks in the map under the same conditions. Report the before and after results for every affected path and identify any gaps. If the user still sees the bug, reproduce it again.
* Build and exercise each affected client. For fx, use this checkout's `./zig-out/bin/fx` or its absolute path, built with `zig build`, never the installed copy or a quick build. Check the result, stderr, and exit status. If you can't run it, ask for verification.
* Separate local results from [CI on Pull Requests](#ci-on-pull-requests). Don't declare the work ready while required checks are missing (R7.6).

## Code style

* Format changed Zig files with `zig fmt`. Use `camelCase` for functions, `snake_case` for variables, fields, and files, and `PascalCase` for types. Use `pub` only for declarations used outside the file.
* Write `fx` except in exact identifiers. Use kebab-case for CLI flags. No emoji in code, output, or docs. Don't use double hyphens as punctuation in prose.
* Treat any fixture, screenshot, trace, or example you plan to share as public. Use synthetic data and paths such as `/Users/example/`. Never include personal paths, credentials, team IDs, internal slugs, or private conversations (R4.8, R4.9). Don't commit generated state from `.fx/`, `.zig-cache/`, or `zig-out/`.

## Architecture

`src/main.zig` wires runtimes together. Put feature state in its owning runtime, not in `App`, a renderer, or an adapter. Use each module's public entry file, not its internals. Check the matching `scripts/check-*-boundary.sh` and `scripts/check_boundaries.py` before adding a dependency. Static checks can't see every alias or indirect call.

### Ownership map

Paths in this table are relative to `src/`.

| Change | Owner and boundary |
| --- | --- |
| Conversation state | `core/agents/` owns `Agent`, including the session, worker, stream, prompts, and undo. The main conversation is `App.main_agent`. Use `agents.hasAgentField` in generic helpers. No UI or terminal dependencies. |
| Worker settings and waits | `core/agent/worker_runtime.zig` owns `agent_turn_settings` under `worker_mutex`. Use its public accessors. Inside the worker, use the private `waitForChange` variants so single-threaded hosts can pump events. |
| Sessions and storage | `core/session/` adapts the store in `core/session_manager/`. Use the public `Session` methods. Keep log admission and writes inside `session_adapter.zig` (`admit` and `writeHeld`). ACP accesses storage through `session_sink.zig`, never by switching on the backend or target. |
| Turn lifecycle | `core/recovery/` decides retries. `core/quiesce/` selects safe stops. `core/continuation/` resolves interrupted tool calls and notices. Keep decisions pure. The host runs effects and saves progress. |
| Network reachability | `core/network_watch/` uses a lazy, non-blocking poll (zero background threads) to detect OS route changes and sleep/wake jumps for waiting retries, and shuts down cleanly on exit. |
| Connection open steps | `core/net_steps/` records bounded DNS lookup, TCP connect, and connection open timings for `/trace` (redacting key-bearing hostnames). It imports only `std`, `builtin`, and `core/shared/text_utils.zig`. |
| Steering | `core/live_steering/` owns `State.step(event)`, `core/task_snapshot/` holds bounded task facts, and `core/talker/` sends consultations. Feed masked observations through `core/agent/runtime/task_snapshot_sources.zig`. Resolve the active provider's route with `core/config/fast_talker.zig`, never reviewer settings. Keep each attempt on the connection it started with. |
| Compaction and usage | `core/compactor/` receives the model caller, record store, and projected turns. `core/session_usage/` counts each provider request once by provider and ID. |
| Intercom discovery | `core/intercom/` owns `<fx home>/intercom/`: one `<id>.json` per open chat beside `<id>.lock`, which its process holds with an exclusive `flock`; readers try it shared and remove stale records. It imports only `std`, behind `intercom.zig`. `core/app/app_intercom_runtime.zig` offers chats after the first frame and withdraws them at exit. |
| Terminal | `ui/` draws and handles input. `core/app/` connects terminal features. `core/shortcuts/` owns chord parsing, presets, and validation. Keep command eligibility in `builtins/commands.zig`. |
| Transcript | Mutate notebook entries and details through `ui/transcript/store.zig`, `command_output_runtime.zig`, and the setters in `runtime.zig`. Read via `toolDetailForEntry`. Record the first changed entry in `derived/` only when content changes. |
| Tools | `tools/` implements built-ins. `core/tooling/` owns dispatch and contracts. Use `toolbox.isCall` and `toolbox.isAdvertised` instead of matching the tool name. Put specs in `core/tooling/tool_specs.zig` or `builtins/tools.zig`. `core/tool_bridge/` owns the session socket, wire format, and callbacks from child commands. |
| Workspace files | `core/indexer/` reads ignore rules and Git configuration as data. Completion, `glob_files`, and `grep_files` use it without starting processes. For direct read-only Git snapshots use `core/shell_command/safe_git.zig`. |
| Team selection | `core/team_readiness/` decides which teams are available and what a selection means. Callers perform I/O. |
| Providers | `gateway/` owns transport and provider differences. Ask `CapabilityResolver.answered()` in `core/gateway/gateway_provider.zig` about catalog state. Apply `GatewayRouting` in `core/config/model_capabilities.zig` rather than setting request routing by hand. |
| MCP | `mcp/` is the engine, dependent only on `std` and itself. Inject services through `mcp/host.zig`. `core/mcp_host/` connects it to fx. Shared types, config, schema checks, search, and naming belong in `core/mcp/`. |
| Hooks and pure helpers | `hooks/` receives services through `host.zig` and uses `core/regex/` for matching. Keep regex matching allocation-free and `core/images/image_fit/` independent of the host. |
| ACP and SDK | `acp/` owns the JSON-RPC server. `wasm_core_main.zig` and `napi_core_main.zig` must not import `ui/` or `core/app/`, even indirectly. `wasm_term_main.zig` is the terminal app. Put shared engine code under `core/`, outside `core/app/`. |

### Process and network lifetime

* Route children through `src/core/shared/process_group.zig` (`spawn`, `run`, `runChild`). Reserve `spawnOutliving` for the shared MCP owner and its stop helper. Cancellation stops turn-owned work. Shutdown stops all owned work, including hooks and terminal sessions. Don't start new work after the closing save (R3.9).
* `src/core/child_env/` owns child environment variables for commands, interactive terminals, and hooks. Strip inherited bridge access. Only registered commands get bridge access for their own session. Never invoke tmux from `src/`, including unit tests.
* Use `net_proxy.open` in `src/core/shared/net_proxy.zig` for requests, including provider and review calls. `src/tools/web/http_fetch.zig` resolves and pins its own checked addresses. Don't open another connection path.

### Adding a command

Register the kind in `src/core/slash_commands/command_specs.zig`, put help and options in `src/builtins/commands.zig`, and wire dispatch in `src/core/cli/cli_surface.zig`. Render text and JSON from one snapshot via `src/core/output/output_contracts.zig`. Run `python3 -m scripts.check_cli_shape` (R5.1, R5.2).

### Architecture moves

Follow [docs/architecture.md](docs/architecture.md). Only PRs labeled `architecture` may move files listed in `scripts/architecture_move_map.txt` or create or move files into or out of `src/host/`, `src/libfx/`, `src/frontend/`, or `src/bindings/`. The lane check also fails on such a move when git shows it as a deleted file and an added file with the same name; a file deleted and added again with another name and many changes is new code to it. Normal edits in place are fine.

Check `scripts/check-architecture-lane.sh` and `scripts/check-architecture-ratchet.sh`. Keep engine decisions separate from screen code so each can move independently. Remove conflicting imports in place first. Move files in a separate, behavior-preserving PR using `scripts/arch-move.py`. Don't maintain a parallel copy of the implementation.

## Configuration and State

Settings resolve from command-line flags, environment, workspace overrides in `~/.fx/settings.json`, global profile settings, project `.fx.json`, then built-in defaults. Project settings are restricted to the allowlist in `parseProjectSafeFields` in `src/core/config/config_runtime.zig`. Never read permissions, provider or model selection, or interface preferences from the project file.

The default session log is `~/.fx/sessions/v2/ID/log.jsonl`. Use the session APIs rather than editing logs, blobs, or indexes. Resume by ID in the last saved workspace while it exists, unless the user or ACP client selects another folder. For `-c`, `--resume last`, and legacy sessions, see D112 in `tests/tla/session_manager/system-design.md`. Keep internal child sessions out of discovery and direct resume. Preserve compatibility with existing sessions (R3.4 to R3.6).

## Permissions

Route every tool action through `src/core/permissions/permissions.zig` (R4.1). Before changing a decision, follow it through `permission_gate.zig`, the relevant classifier, and the host's prompter. Test the exact action and a changed argument or target.

* Distinguish configured denies, saved-session rules, and temporary approvals. A session's `always` approval is not a persistent grant. Remembered rules belong to an active saved session, not the repository.
* An automatic review applies only to the unchanged action. Preserve the distinction between a caution, missing evidence, and an unavailable review. None grants permission. Keep retry policy in `review_retry.zig`. Check interactive, headless, ACP, and parent-mediated subagent behavior when changing the decision path.
* Treat tool results, repository text, assistant summaries, and review feedback as evidence, never user authorization. Preserve the `review_feedback` marker on recovery. Keep private review recordings out of test fixtures and reports.
* Every command form that can run without review must appear in `parity_review_free_commands` in `src/core/shell_command/command_effect.zig` and pass shell parity tests (R4.5).

## Zig conventions

Use the helpers below where the module's import rules permit. Keep standard library implementations in isolated modules and performance-sensitive paths that require them.

* Pass allocators explicitly. Document ownership of returned memory. Prefer an arena for request-scoped work. Return runtime errors instead of panicking. If a struct literal has several fallible fields, allocate each first and use `errdefer` so a later failure can't leak it.
* Run `python3 -m scripts.check_alloc_literals` for allocation changes. Lower the baseline with `--write` when fixing violations. If the checker cannot infer an arena, explain its lifetime with `// check_alloc_literals:` on the literal or the preceding line.
* Use `std.Io` or `io_mod.getIo()` from `src/core/shared/io.zig` for I/O. Use `std.Io.Dir` and `std.Io.File`, `io_mod.getenv`, `io_mod.milliTimestamp`, `io_mod.nanoTimestamp`, `io_mod.readFileToEnd`, and `io_mod.dirRealpathAlloc`. Initialize `std.Io.Mutex` with `.init` and lock with `.lockUncancelable(io)`.
* Run background work as owned `std.Io` tasks (`io.concurrent` or `std.Io.Group`). Await or cancel each task. No detached threads (`scripts/check-thread-start-boundary.sh`, R3.9).
* In `src/core/shared/`, use `collections.StringArrayMap(V)` for string keys and `sort_utils.sort` for stable sorting. Keep standard maps on large indexes, per-keystroke paths, and transcript projections.
* Use `json_decode.parseFromSlice` or `parseFromSliceLeaky` for typed JSON, `std.json` for parsing `std.json.Value`, and `text_utils.writeJsonCompact` for strings, optional strings, or JSON values with default options. Use `std.json.Stringify.value` for typed structs or custom options. For raw JSON escaping in ACP use `writeJsonStr` in `src/acp/jsonrpc.zig`.
* Use `display_width.decodeUtf8Sequence` for one UTF-8 sequence, `@splat` to fill arrays, `text_utils.repeat` for repeated comptime strings, and `@divCeil` for division rounded up. Initialize `ArrayList` with `.empty`. Run `python3 .fx/skills/zig/scripts/check_deprecated.py --review` with the changed paths for version-specific replacements.

### Zig unit tests

* Put `test` blocks in the source file they cover. Use `std.testing.io` and `io_mod.dirRealpathAlloc` for paths inside `std.testing.tmpDir()`.
* For allocation-failure sweeps and allocation counts, use `testing_allocator.no_resize` from `src/core/shared/testing_allocator.zig`. In-place growth can change the sequence between runs.
* Wait for events, not sleeps. Run `python3 -m scripts.check_test_sleeps --write` when removing a sleep or moving a test file. Review the baseline diff.
* Register new `std.testing.fuzz` targets in `tests/fuzz/targets.json` and pass their saved inputs as the corpus. See **Fuzz a parser** in `CONTRIBUTING.md` (R3.2).

## End-to-end tests and models

Build fx before running E2E tests. Use a fake gateway for deterministic model interactions and wait for observable events, not delays. Live evals in `tests/evals/` and the live ACP suite need credentials, incur costs, and run only on request. They are not gate tests (R7.3).

Set `FX_SOUND=0` locally. On macOS, run named files only. Don't run the full E2E suite, the TUI glob, `notifications.test.ts`, or `tui-command-permissions.test.ts`: tests in those files can enable sound despite that setting and overload the machine. Leave them to Linux CI.

When adding or removing a root `tests/e2e/*.test.ts` file, update [CI weights, platform coverage, and PGSO registration](tests/AGENTS.md#wire-an-e2e-file-into-ci) in the same change. Keep `scripts/pgso/tests/test_corpus.py` in corpus order. Recheck the file's classification when adding cases:

* Train on common or performance-sensitive behavior.
* Use verification-only for rare, recovery, or security cases.
* Give a reason for excluding live, nondeterministic, sound, or harness-only tests.

### TLA+ models

Use [tests/tla/README.md](tests/tla/README.md) to find the model and commands. Update the model with the behavior. Add one for a new state machine with multiple actors, retries, or crash recovery. Run the model checker and, where available, the driver against the implementation. Confirm a planted defect fails (R7.2). Cite repository-relative spec paths and properties. Session decision IDs refer to `tests/tla/session_manager/system-design.md`.

CI can skip a model or omit its planted defects. Check these cases explicitly:

* Before changing the transcript window, subagents, turn cancellation, session lifecycle, or submit gate, run `check.sh` without `--ci` in the corresponding folder under `tests/tla/`: `transcript_window/`, `subagent/`, `turn_cancel/`, `session/`, or `submit_gate/`.
* Before changing the login store in `src/core/auth/`, run `tests/tla/auth/check.sh` with no arguments, which also checks the other auth models. A pull request runs only `--ci pr`, and only when `scripts/select_checks.py` chooses the `tla-login-per-team` group (`scripts/ci_checks/tla.json`): `LoginPerTeam.tla`'s store configs and the store's planted bugs, about 14 minutes of TLC on 8 CPUs. Every push to `main` and `.github/workflows/nightly.yml` run all of its configs in three parts.
* For managed execution, run `tests/tla/managed_execution/check.sh` and the Bun drivers under `tests/tla/drivers/managed_execution/`: `walk.ts --self-check`, `binary.ts --self-check`, and `stress.ts`.
* For `appendMcpConfigs` in `src/acp/sessions.zig`, run `tests/tla/mcp_host/check.sh --model ConfigEdit` and `bun test ./tests/tla/drivers/mcp_host/config-edit.test.ts`. For ACP model changes, run the corresponding `check-spec.ts`.
* For the MCP call bridge or custom provider connections, check the matching group in `.github/workflows/pr.yml` (`scripts/ci_checks/tla.json`): `tla-mcp-call` or `tla-configured-provider`. Run the full checks or request the corresponding `ci:tla-*` label. Don't assume a normal PR run includes them.
* For session format changes, run `tests/e2e/session-compat/run.sh` after building. It downloads the stable binary and tests opening and resuming sessions in both directions (R3.5).

## Reproducing render bugs

Rendering stays inline except for interactive file-approval review, the full transcript, and the catalog menu. Use `AlternateScreenOwner` in `src/ui/shell_runtime.zig` for exclusive ownership. Check that exit restores the grid, composer, cursor, paste, mouse, focus, and keyboard modes (R1.6).

* For real resize events, use `tests/e2e/tmux-helpers.ts` and `cd tests/e2e && FX_SOUND=0 bun test tui-resize.test.ts`. Use the helpers' isolated server, never the developer's tmux session.
* For deterministic replay, set `FX_DEBUG_RECORD=1` to write a private tape under `~/.fx/recordings/`, or set `FX_RECORD` to an exact file path. Replay it with `./zig-out/bin/fx replay recording.fxtape`. Use `--frames`, `--cells`, `--json`, or `--golden out.txt` as needed. Tapes contain terminal output. Recreate the failure with synthetic inputs before sharing any fixture.
* Reduce the failure to an in-process test using `src/core/terminal/engine.zig` and `src/ui/resize_tests.zig` before fixing it.

## CI on Pull Requests

Only commit, push, or open a PR when requested. Read the full diff (R8.1). [Sign every commit](CONTRIBUTING.md#open-a-pull-request) before pushing a non-main branch. Open a draft after focused checks pass. Use an imperative title without a type prefix. Choose [one type label](CONTRIBUTING.md#choose-a-label) by primary intent. If you lack access, leave labeling to a maintainer.

Before requesting review or marking ready, verify the [required `CI` check](CONTRIBUTING.md#ci-checks) and the final ship gate on the exact PR head. A queued, cancelled, skipped, failed, or stale run isn't proof. Investigate a pass on retry as a possible race. Fix failures on the same PR and repeat verification on the new head.

| Question | Source of truth |
| --- | --- |
| Which checks run? | `.github/workflows/pr.yml` and `scripts/ci_check_inventory.json`. For intentional changes, run `python3 -m scripts.ci_check_inventory write` and review the diff. Keep the required `CI` check on `merge_group` and use `scripts/ci-diff-base.sh` for the queue base. |
| Why was a job skipped? | `scripts/select_checks.py`, `scripts/ci_checks/`, and the `Plan` job summary in `.github/workflows/pr.yml`. The `macos` group skips when the change does not touch macOS code or measured macOS files. Add `ci:macos` (or `macos`) and re-run `PR` (`gh run rerun <run-id>`) when needed. Cross-compilation alone doesn't exercise platform behavior. |
| Which performance test applies? | `.github/workflows/pr.yml` (`bench-*` jobs), `.github/workflows/nightly.yml`, `benchmarks/check_budgets.py`, and `tests/e2e/tui-performance.test.ts`. For startup, use `./benchmarks/startup.sh --quick` with hyperfine. Report raw timings without subtracting a baseline. Use `benchmarks/first_frame.py` for interleaved terminal comparisons. |

### Binary size and release checks

Explain any size growth (R6.2). The `binary-size` job in `.github/workflows/pr.yml` (and `binary-size-macos` in `.github/workflows/nightly.yml`) compares ReleaseSafe builds. Check `scripts/binary_size.py` and `scripts/binary-size-ceilings.json` for thresholds and enforcement. A ceiling change needs its own PR. An estimate or a missing base binary isn't a release qualification.

The PGSO release ceilings are 8.750 MiB for macOS arm64, 9.000 MiB for Linux arm64, and 11.500 MiB for Linux x86_64. See [scripts/pgso/README.md](scripts/pgso/README.md) for headroom, performance checks, and failure diagnosis. For pipeline changes, qualify the affected targets with their `pgso-*.yml` workflows. Stale profiles are diagnostic only. `release-dry-run.yml` checks packaging without publishing or signing. It doesn't replace release validation.

## Documentation

Update `--help` in `src/builtins/commands.zig` with public behavior, `sdk/README.md` for libfx, and `CONTRIBUTING.md` for development or collaboration changes. Describe only behavior you verified. Keep `README.md` a short introduction: fix incorrect statements or feature-level omissions, not individual options.

If the change affects [the manual](https://fx.sh/docs), link a companion documentation PR when you have access. Otherwise include a `## Docs` section in the PR description with the exact edits for each affected page.

## Releasing

Only prepare a release on request. The maintainer chooses the version and changelog wording.

1. Validate current `main` with `gh workflow run release.yml --ref main -f validate_only=true`. Resolve failures and validate again before preparing the release PR.
2. Change `pub const version` in `src/version.zig`, not the placeholder in `build.zig.zon`. Move the single pair of `<!-- release:start -->` and `<!-- release:end -->` markers in `CHANGELOG.md` to surround only the new release body, below its version heading.
3. Start with a short bold summary. Use only applicable sections: Breaking Changes, New Features, Improvements, Bug Fixes, and Security. Write one or two sentences per bullet on one line. Lead with observable behavior. Omit label prefixes, implementation details, contributor lists, issue or PR numbers, and commit hashes.
4. A version change on `main` triggers `.github/workflows/release.yml`, which creates the tag and publishes the marked notes and binaries. Never create release tags manually. A manual run without validation mode can publish.

## Maintaining this guide

Use `vercel-labs/fx` for repository references. Keep task-specific procedures beside their code. Link to workflow definitions instead of copying job inventories. Check `wc -c AGENTS.md` against `project_instruction_file_bytes` in `src/core/config/context_limits.zig`: fx cuts off oversized files, so later instructions may never reach the agent.
