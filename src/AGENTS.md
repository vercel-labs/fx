# src

## The shape of the code

fx is moving from today's layout to a target layout. New code goes into the target folders; old code moves there step by step. `docs/architecture.md` has the full plan, and where each of today's folders goes.

Today most code is in `src/core/<area>/`, with `src/acp/` (editors), `src/gateway/` (model providers), `src/mcp/` (MCP), `src/tools/` (the agent's tools), and `src/ui/` (the terminal screen). `src/protocol/` is the first target folder.

The target:

```text
src/
├── libfx/        the kernel: agent loop, tool runner, sessions, model formats, MCP, skills; decides everything; imports nothing else in src/
├── protocol/     ACP v1 and sh.fx messages; imports nothing
│   └── libfx/    turns libfx events into messages; imports only libfx and protocol
├── host/         runs a session: gives libfx the disk, network, processes, tools, and logins; never imports the TUI
├── frontend/
│   ├── tui/      the terminal screen; imports only protocol
│   └── ask/      fx ask
├── bindings/     libfx.node and the WebAssembly builds
└── main.zig      starts the host and the TUI
```

How they talk: the TUI sends the user's input as messages and draws the messages it gets. The host passes them to libfx. libfx decides, and asks the host to do every disk, network, and process action.

A folder imports only what its line allows. In the target folders, a forbidden import does not compile (RULES A5).

## The rules

### One module, one job (RULES A3)

A module is a folder with one job that you can say in one sentence without "and". Put new code in the module whose job it is; if none fits, make a new module, never a mixed one.

- Wrong: a `utils/` folder with retry waits, path helpers, and color codes.
- Right: retry waits in `recovery/`, paths in `workspace/`, colors in `themes/`.

### One front door (RULES A3)

Each module has one public file, named after the module, such as `recovery/recovery.zig`. Other code imports only that file. The module can then change its inside without breaking anyone.

- Wrong: `ui/` imports `recovery/backoff.zig` to read one number.
- Right: `recovery.zig` exports what others need, and `ui/` imports only `recovery.zig`.

### Pure core, thin driver (RULES A2)

A decision is a pure function: it takes the state and an event, and returns the new state and a plan. It does no I/O, and reads no clock, random number, or global. A thin driver does what the plan says. Then every decision can be tested with plain values, and replayed exactly.

- Wrong: the retry code sleeps, reads the clock, and sends the request itself.
- Right: `recovery.step(state, event, now_ms)` returns a plan such as "wait 2,000 ms, then resend"; the driver waits and resends. (`src/core/recovery/recovery.zig` already works this way.)

### libfx decides; front-ends draw (RULES A1)

Every decision lives in libfx: the agent loop, tools, retry, recovery, permissions, sessions. A front-end (the TUI, an editor, an app) only draws what it gets and sends what the user does. Then every front-end behaves the same.

- Wrong: the TUI decides whether a tool call needs approval.
- Right: libfx decides and sends "approval needed"; the TUI draws the question and sends the answer back.

### Define each thing once (RULES A4)

Each piece of state, rule, and limit is defined in one place, by its owner. Everyone else reads it from there.

- Wrong: the 256-subagent limit is written as a number in `subagent/`, and again in `ui/` for the message.
- Right: the subagent module exports the limit, and `ui/` reads it.

### Save state only through the store (RULES D1, D2)

Saved state is written only by the store, through its API, and only by the host of the session. Save before you show: if the user saw it, it survives a crash. Replace a file with an atomic rename, never in place. Only the folders in "Folders that save state" below may write saved state.

- Wrong: a feature writes its own JSON file next to the session.
- Right: the feature adds a record through the store's API; the store writes it, forces it to disk, and the durability tests cover it.

### One owner frees everything (RULES D7)

Every process, file, lock, connection, and task has one owner. The owner frees it on success, error, cancel, and signal. No detached threads.

- Wrong: a thread watches a file and nobody stops it; it outlives the session.
- Right: the session owns the watcher, and stops and joins it when the session ends, also on cancel and on error.

### Use ACP and MCP; invent no protocol (RULES A6)

Front-ends speak ACP v1 plus the sh.fx extensions; tool servers speak MCP. A new need becomes an sh.fx extension, written in the extension spec in `src/protocol/spec/`.

- Wrong: a private JSON message over a new socket, so the desktop app can read the token count.
- Right: an sh.fx notification in the extension spec, which any other ACP client can ignore.

### No dead code; every byte pays (RULES A7, P3)

No unused code, declaration, or import, and no near-copy of a function that exists. Every PR reports its binary size change, and growth needs a reason.

- Wrong: copy a duration formatter into a new file and change one line.
- Right: use the existing function, or change it so it serves both callers.

#### Binary-size guardrails

Read `.fx/skills/fx-binary-size/SKILL.md` before adding large structs, formatting, tracing, `std` imports, crash/signal code, or touching `scripts/split_opt_*`.

- `fx` is always a single static `ReleaseSafe` binary; never use `ReleaseSmall`, `ReleaseFast`, or `@setRuntimeSafety(false)`, and never drop features or safety checks.
- Use `fmt_rt` (`src/core/shared/fmt_rt.zig`) for cold-path formatting (keep hot/streaming loops and std-only `src/protocol/` on `std`), and pass `{t}` plus the error value (not `{s}` plus `@errorName`) to `debug_trace.logf` and `eventf`.
- Release arenas, parsed JSON, and allocating writers via `mem_utils.deinit_arena_ref(&arena)`, `mem_utils.deinitParsed(parsed)`, and `mem_utils.deinit_writer_allocating(&out)` (`src/core/shared/mem_utils.zig`; `RULES D7`).
- Leave fixed buffers `= undefined` with an explicit length field, use `initInto(self: *T, ...)` for large structs, pass large structs by `*const T`, wrap repeated `!BigStruct` error returns with `inline fn failX` / `noinline fn failXDynamic`, and fold large outer `defer` chains into one `*ExitScope`.
- Avoid forbidden `std` pulls (`std.math.big`, `std.heap.SmpAllocator`, `"{b64}"`/`"{b64e}"`, `std.base64.standard`, `std.json.innerParse`, `@tagName` on `std.posix.E` or `std.Target.Os.Tag`); use `json_decode`, `std.base64.Base64Encoder.init`, `std.enums.tagName`, and `command_admission.osTagName`.
- Gate dev features on `comptime experiment_build.included` (`RULES H4`), `libfx_journal` on `comptime builtin.is_test or build_options.libfx_kernel`, and test fault hooks (`fail_at`, `InjectedCrash`) on `comptime builtin.is_test` / `build_options`. Prefer `collections.List(T)` for cold non-`u8` lists and keep cold shared helpers `noinline`.
- Keep crash and signal handlers free of `io_mod`, `debug_trace`, and `futexWake` so `compress-cold-rodata` keeps `skipped_sink_auto_reachable == 0`. Never raise `scripts/binary-size-ceilings.json` or guard baselines in a code PR (`RULES M2`, `RULES P3`).

### Allocators and errors (RULES A8)

Pass the allocator as an argument. Return an error; never panic on bad input or a failed system call. Say in the doc comment who frees the memory a function returns.

- Wrong: a library function allocates with `std.heap.page_allocator`, and hits `unreachable` when a file is missing.
- Right: `fn load(alloc: Allocator, path: []const u8) !Session` returns `error.FileNotFound`, and its doc comment says "the caller frees the session with `deinit`".

## When you change code here

1. Find the module that owns the behavior: where its state or rule is defined (see "Define each thing once").
2. Read its front door file and its tests before you change anything.
3. Keep the change inside that module. Use other modules only through their front door. If a front door lacks what you need, add it there, in the same PR.
4. Put each new decision in a pure function, and its I/O in the driver (see "Pure core, thin driver").
5. Test it as `tests/AGENTS.md` says: from the outside, through the release build, with traces on.
6. A change in a folder that saves state is tagged "durability", and runs the full durability tests (see "Folders that save state").

## Folders that save state

A folder that writes to disk is one of 3 kinds:

| Kind | Examples | A change there |
|---|---|---|
| fx's saved state | sessions, settings, logins, MCP logins | is tagged "durability", and runs the full durability tests |
| the user's files | the file tools, shell command effects | is tagged "durability"; the user's file is always the whole old or the whole new version |
| temp or cache | images, the indexer | no tag; it must be safe to delete at any time |

`scripts/durability_folders.json` (planned) will list every folder that may write to disk, with its kind, so CI can reject disk writes outside the list and tag PRs that touch a "state" or "user files" folder for durability tests. The list may only shrink, as code moves into the store and the host. Adding a folder needs a maintainer's OK (RULES M2).

## Never

- Never import a file inside another module; use its front door (RULES A3).
- Never put I/O, a clock read, a random number, or a global in decision code (RULES A2).
- Never put a decision in a front-end (RULES A1).
- Never write to disk outside a listed folder, and never write saved state around the store (RULES D1, D2).
- Never block typing or drawing on the network, a child process, or the disk (RULES H3).
- Never start a thread or a process without an owner that stops it (RULES D7).
- Never add a third-party dependency. Fork it, port it to Zig, and keep only what fx uses (RULES H6).
- Never add to a list of allowed old violations, such as the architecture ratchet or the durability list. Only shrink it (RULES M2).

## Before you finish

- Run `zig fmt --check src/`, and the unit tests of what you changed: `zig build test-fx -Dtest-filter='<name>' --summary all`.
- Run `python3 -m scripts.check_binary_size_hygiene` (see `.fx/skills/fx-binary-size/SKILL.md` for full symbol and split-opt artifact checks).
- Run the static checks your change can affect, such as `scripts/check-architecture-ratchet.sh` and the `scripts/check-*-boundary.sh` of the module.
- Run the outside checks that `tests/AGENTS.md` names for your change.
- In the PR, show: the binary size and startup change against the base (RULES P3); which checks ran, and what they do not cover (RULES V8); and for a change in structure, the architecture before and after, as a Mermaid diagram (RULES W8).
