# Architecture: the target layout

fx is moving to a layout where each part is its own Zig module, reached only through its front door: libfx (the engine), the host (the session's leader), the protocol (ACP v1 plus the `sh.fx` extensions), the front-ends, and the SDK bindings. fx stays one binary, and the host and the TUI still run in one process. The split lets any front-end follow a session through the protocol and keeps the SDK builds free of host, TUI, and tool code.

This file holds the target layout and where today's code goes. The work happens in small pull requests with the `architecture` label. No other pull request creates `src/host/`, `src/libfx/`, `src/frontend/` or `src/bindings/`, or moves a file on the move map.

## Target layout

```text
src/
├── libfx/          engine, the default brain; imports nothing else in src/
│   ├── lib.zig     the only public file
│   ├── agent/      agent loop, steering, compaction, subagent logic
│   ├── tools/      tool runner and empty registry; asks the host on every call
│   ├── session/    sessions, and the session log's format, schema and fold
│   ├── model/      model request and stream formats
│   ├── mcp/        MCP client protocol, with no I/O
│   └── skills/     skill loading logic
├── protocol/       ACP v1 + sh.fx message types and JSON codec; imports nothing
│   ├── acp/        ACP v1 types, generated from the copied ACP schema
│   ├── fx/         sh.fx extension types
│   ├── spec/       the fx extension spec: sh-fx.md, sh-fx.schema.json, ACP's v1 schema and license, client tests
│   └── libfx/      libfx events to protocol messages; the only part that imports libfx
├── host/           fx host, the session's leader; imports libfx, protocol and protocol/libfx
│   ├── host.zig    fills the sockets, runs the main and side agents; session storage and permission policy
│   ├── prompt/     fx's system prompt
│   ├── profile/    ~/.fx
│   ├── auth/       fx login, keychain
│   ├── tools/      the fx tool pack
│   ├── power/      files, processes, network, HTTP
│   └── serve/      the local socket; serves the protocol to followers
├── frontend/
│   ├── tui/        imports protocol only
│   └── ask/        fx ask
├── bindings/       imports libfx, protocol and protocol/libfx; the fx-term.wasm entry also imports host and frontend/tui
│   ├── napi/       libfx.node
│   └── wasm/       fx-core.wasm, fx-term.wasm
└── main.zig        starts the host and the TUI
sdk/                JavaScript side of the bindings
```

Only `src/protocol/spec/` exists today. The other target folders do not exist yet.

## Import rules

1. `libfx/` imports nothing from `protocol/`, `host/`, `frontend/` or `bindings/`.
2. `protocol/` imports nothing. Clients in other repositories, and a bridge to another brain, use the messages without libfx.
3. `protocol/libfx/` imports only `libfx/` and `protocol/`. The host and the bindings both use it, so the SDK speaks ACP plus the fx extensions.
4. `host/` imports `libfx/`, `protocol/` and `protocol/libfx/`, never the TUI.
5. `frontend/tui/` imports only `protocol/`.
6. `bindings/` imports `libfx/`, `protocol/` and `protocol/libfx/`, so `libfx.node` and `fx-core.wasm` hold no host, TUI or tool code. The `fx-term.wasm` entry is the one exception: it is the terminal app, so it also imports `host/` and `frontend/tui/`, as `main.zig` does.

When a part becomes its own module, a wrong import fails the build.

## Where today's code goes

The left column lists every path on the move map, `scripts/architecture_move_map.txt`, which `scripts/check-architecture-lane.sh` reads. A folder ends with `/` and covers every file in it. When a move pull request runs `scripts/arch-move.py`, the script rewrites each moved path in this table and in the move map the same way, so the two stay in step.

| Today | Goes to |
| --- | --- |
| `src/core/agent/`, `src/core/session/`, `src/core/compactor/`, `src/core/subagent/`, `src/core/skills/`, `src/core/mcp/` | `src/libfx/` |
| `src/core/tooling/`, `src/core/permissions/` | the tool runner and asking the host to `src/libfx/`; `src/core/tooling/tool_admission.zig` and the `src/core/tooling/file_mutation*` checks to `src/host/tools/`; the `auto` reviewer (`src/core/permissions/auto_classifier*`) to `src/host/` |
| `src/builtins/gateway/permission_reviewer.zig` | `src/host/`, with the rest of the `auto` reviewer, as host policy |
| `src/core/session_manager/` | the log format, schema and fold to `src/libfx/session/`; storage (`storage.zig`, with its locks, hard links and renames) to `src/host/` |
| `src/mcp/` | `core/` and `protocol/` to `src/libfx/mcp/`; `io/` (HTTP, TLS, processes) to `src/host/power/` |
| `src/tools/`, `src/builtins/tools.zig` | `src/host/tools/` |
| `src/core/config/`, `src/core/auth/`, `src/core/hosts/`, `src/core/workspace/`, `src/core/execution/`, `src/core/shell_command/`, `src/core/terminal/` | `src/host/` |
| `src/gateway/` | request and stream formats to `src/libfx/model/`, HTTP to `src/host/power/` |
| `src/acp/` | ACP messages to `src/protocol/` and `src/protocol/libfx/`, serving to `src/host/serve/` |
| `src/ui/` | `src/frontend/tui/` |
| `src/core/app/` | running agents to `src/host/`, the screen to `src/frontend/tui/` |
| `src/core/agents/` | the session and worker to `src/libfx/`, drafts and on-screen prompts to `src/frontend/tui/` |
| `src/core/cli/` | `fx ask` to `src/frontend/ask/`, the other commands to `src/host/` |
| `src/napi_core_main.zig`, `src/wasm_core_main.zig`, `src/wasm_term_main.zig` | `src/bindings/` |

A path that is not in the table stays where it is until a later change decides its place.

## How the move is guarded

- `ci/arch-v2/run.py` runs `scripts/check-architecture-lane.sh` on every pull request without the `architecture` label. The check fails when the pull request creates `src/host/`, `src/libfx/`, `src/frontend/`, `src/bindings/`, or a folder inside them, renames a file into or out of them, or renames a file on the move map. It sees a move when git finds the rename, or when a file leaves its place (deleted, or renamed by git to another path) and a new file with the same name is added, which is how git shows a move with many changes. A file deleted and added again with another name and many changes is new code to the check, not a move. Edits, and new files in folders that already exist, pass.
- `scripts/check-architecture-ratchet.sh` counts the imports that point the wrong way, from the TUI to the engine and from the engine to the TUI and `src/core/app/`, and fails when a file's count goes up. Its baseline is `scripts/architecture_ratchet_baseline.json`.
- No script checks the order of the work; it is the plan's rule. Code changes in place first, with the same behavior. A part moves only after nothing imports it the wrong way, and the move is a pure move made by `scripts/arch-move.py`. The script rewrites the paths that name a moved file, except in the files it keeps as written, such as `CHANGELOG.md` and the E2E tests and TLA+ models that the arch-v2 rules freeze; it lists those for a person to check.
