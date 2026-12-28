# Session Manager (Sessions v2) Design And Contracts

This document is canonical for the v2 format, API, contracts and decisions,
and the TLA+ specs in this folder model each step. It began as the design proposal and was kept
current through implementation, so the Decisions section also records what
implementation found. Decisions D1 to D19 were settled on 2026-09-27.

## Intent

**Outcome:** one self-contained Zig module, the session-manager, owns
everything about fx sessions:
- storage;
- the live-session lifecycle: create, append, resume, fork, close, delete;
- crash recovery and listing.

Each session is one append-only JSONL log. The interactive app, `fx ask`,
ACP, subagents and the wasm SDK reach sessions only through its API. It is
built and proven standalone, then wired into fx next to v1, then replaces
v1.

**Constraints and non-goals** that shape this design:
- Zig and the standard library only;
- no I/O until the first session call, because of the 2 ms startup budget;
- Linux and macOS;
- the host thread models;
- no daemon and no second writing process.

## Repository Evidence

All paths are relative to fx at `46408935b`.

- `src/core/session/session_store.zig::Store` (line 526) is the front desk. Its
  47 public methods open, list, delete and migrate; none of them appends.
- `src/core/session/session_log.zig::LoadedWritableSession.appendEvent`
  (line 3353) is the only writer. It routes six update kinds to four files.
- `src/core/session/session_log.zig::ConversationWriter.writePrepared`
  (line 537) does a positional write plus a plain `fsync` on every append.
- `src/core/session/session_log.zig::ConversationWriter.init` (line 150)
  cuts a torn frame and discards an unfinished turn on open.
- `src/core/session/session_event.zig::Envelope` (line 847) and
  `src/core/session/session_event.zig::ConversationEvent` (line 174) are
  today's line envelope and history event kinds.
- `src/core/agent/runtime/deps.zig::AgentRuntimeDeps` (line 189) holds the
  persistence callbacks the agent loop uses.
- `src/core/agent/runtime/orchestrator.zig:3857` (`persistRecoveryCheckpoint`)
  rebuilds the whole current turn at each of 13 step boundaries.
- The four host copies of the save logic:
  `src/core/app/app_session_runtime.zig::Persistence` (line 1210),
  `src/core/cli/cli_ask.zig:3102`, `src/acp/prompt.zig:2143`,
  `src/core/subagent/execution.zig:509`.
- `src/core/app/app_session_runtime.zig:2604` and `:1754` make `-c` remember
  only the interactive app's sessions; `session_store.zig:1168` resolves
  `--resume last` as the newest session in the workspace from any host.
- `src/core/session/session_log.zig:4060` shows today's atomic publish.
- `src/core/hosts/runtime_profile.zig::native` and `::wasm` are the capability
  profiles; wasm sets `js_host_sessions`.
- `sdk/fx-sdk.js:922` shows the embedder-supplied `sessionStore` with
  `load`, `commit(id, bytes, expectedRevision)`, `list` and `remove`; it
  backs `src/core/session/js_host_session_store.zig`.
- `src/acp/sessions.zig:45` (`handleNewLibfxSession`): the N-API host keeps
  sessions in memory only.
- `build.zig.zon` has no dependencies.
- End-to-end coverage: `tests/e2e/session-recovery.test.ts`,
  `tests/e2e/tui-resume-brutal.test.ts`,
  `tests/e2e/tui-interrupt-recovery.test.ts`, `tests/e2e/acp.test.ts`,
  `tests/e2e/cli.test.ts`, `sdk/tests/test-term-session-resume.mjs`.

## Current System And Contracts

**Current flow and owner:** the agent loop calls one of four host callbacks.
The host's own copy of the save logic calls `LoadedWritableSession`, which
writes five files. wasm writes whole snapshots through the embedder's
`sessionStore`. `Store` owns opening, listing and deleting; nothing owns the
live session as a whole.

**Binding contracts v2 must keep:**
- **One writer.** One writing process per session. A contender waits up to 2 s,
  then gets Busy.
- **Crash safety.** Committed turns survive an fx crash. An unfinished turn is
  never silently continued after an unclean exit, and asking stays sticky
  until the turn is resolved (`session_log.zig:38` comment).
- **Resume by id, by `--resume last` and through the picker.** `--resume last`
  means the newest session of any host.
- **`-c` returns to the session the interactive app last worked in (D104).**
  `fx ask` and ACP runs never change it.
- **Portability.** Sessions are global and portable, and each tracks
  `workspace_root` (fx `docs/reference.md`, Configuration and State).
- **Children.** Child sessions stay out of discovery and cannot be resumed
  directly. The parent collects a child's result by work id.
- **What survives resume.** Preferences, title, permissions, usage and the
  conversation language.
- **wasm embedders' `sessionStore` API keeps working.**
- **Private files.** Session folders are created `0700`, files `0600` and
  blobs `0400` (D49), and
  paths are opened without following symlinks, as v1 does
  (`session_log.zig:25`, `io_mod.VerifiedDir`). Sessions contain code and
  secrets.
- **Startup stays within the per-command budget.**

## Proposed Delta

**Approach:** add one module that owns session storage and the live-session
lifecycle.
- A session is a folder with `log.jsonl`, `lock` and `blobs/`.
- State is the fold of the log.
- The manager assigns `seq`, enforces the turn rules and takes every lock.
- fx reaches it through one adapter file.
- v2 is the only store; a v1 session converts when it is opened (D53, D59).

**Preserved:** every binding contract above, the host entry points, the
`sessionStore` SDK API, and the agent loop's existing callbacks.

**Changed:**
- **One log holds everything:** preferences, title, permissions, usage,
  workspace, conversation language, fx recovery details and children. v1 spread these over five
  files plus a child registry.
- **Streamed turns (D10).** Each completed piece of a turn is appended as it
  happens, through one new agent-loop callback, `append_turn_piece` (D12).
  The recovery checkpoint shrinks to fx's small recovery details.
- **No truncation (D1).** An unfinished turn gets `turn_interrupted` on
  reopen instead of being cut. `recovery.json`, `recovery.asked` and
  `owner.live` go away; flock is the only liveness signal.
- **Sync at durability points only (D3).** A plain `fsync` on every platform,
  and no fsync per line.
- **Lazy creation (D2).** A session folder is created at the first turn. There
  is no startup I/O and no delete-if-empty logic. Reads create nothing: with
  no root, `open(.resume)`, `read`, `get_blob` and `verify` return NotFound
  and `list` returns an empty page.
- **Checksums (D4).** Every line ends with a CRC32C field.
- **Snapshots (D7).** Snapshots after each compaction and every ~64 KB bound
  resume cost. The transcript is paged on demand.
- **Blobs (D6).** Large bodies move from fx's four stores into per-session
  blobs.
- **Index.** `index.jsonl`, derived and rebuildable, replaces
  `.resume-catalog`. It records host and open time, which keeps `-c` distinct
  (D11).
- **Children in the parent log.** They replace `children.json`,
  `children.lock`, `owner.json`, `control.json` and `relationship-index.bin`.
- **Fork is new** and starts only at turn boundaries (D5).
- **v1 conversion (D8).** A one-time background conversion carries every v1
  session into v2.
- **wasm (D9).** wasm persists through a JS-host storage level (L0) over the
  unchanged `sessionStore`.
- **Hosts hold no session locks.** The four host copies of the save logic
  collapse into the adapter.
- **Terminal state leaves the session folder (D13).** Hosted terminal state
  moves to an fx-owned `~/.fx/terminal/{session-id}/`, like Unix
  `/var/lib/{service}`. The terminal store keeps its own recovery protocol;
  only its base path changes.
- **Diagnostics through the caller (D14).** The manager reports every repair
  or drop through one optional callback; the adapter forwards it to
  `debug_trace`.
- **Session commands keep working (D15).**
  - `fx session recover` forks at the last good turn.
  - `fx session migrate` runs the conversion.
  - `fx sessions`, `fx session last|{id}` and doctor map onto `list`, `read`,
    `verify` and `rebuild`.

### On-disk layout

```text
~/.fx/sessions/v2/   inside v1's folder, which v1 skips (D19)
  index.jsonl        session list, one line per change, derived
  index.lock         flock held while appending to or rewriting the index
  .tmp/              staging for new, forked and imported sessions
  .trash/            sessions being deleted
  {id}/
    log.jsonl        the session; append-only; the only source of truth
    lock             empty file held with flock by the writing process
    blobs/{sha256}   large bodies, content-addressed, immutable
```

On wasm, the embedder's `sessionStore` holds each session's `log.jsonl`
bytes under its id, and the manager keeps the index in memory, rebuilt from
`list()`. Where blobs live on wasm is still open (inline in the log, or as
separate `sessionStore` entries), and the format gains nothing for it until
that is settled.

### Line format (persisted contract)

One event is one JSON object followed by `\n`. The last field is always
`crc`:

```text
{"v":1,"seq":7,"ts":1727400000000,"kind":"turn_committed","turn":1,"crc":"1a2b3c4d"}
```

- **Envelope:** `v` (format version), `seq`, `ts` (ms), `kind` and `crc`
  belong to the manager. Kind-specific fields sit between `kind` and `crc`.
  `data` holds fx content, which the manager stores but never interprets.
- **`crc`:** CRC32C, as 8 lowercase hex digits, of the exact bytes of the line
  before `,"crc":"`. The line stays valid JSON, so `jq`, `grep` and `tail`
  keep working.
- **`seq`:** starts at 1 on `session_created` and goes up by exactly 1 per
  line. Only the manager assigns it.
- **`ts`:** stamped by the manager. The one exception is a Session opened
  with `.import`, which keeps each event's original `ts`.
- **Validity:** a line counts only when it ends with `\n`, parses, and its
  `crc` matches.
  - A final line that is incomplete or fails those checks is torn and gets
    cut on open. That is the only shape a crash can leave.
  - A failing line before the final one, or a `seq` gap anywhere, makes the
    session readable only up to the last good line. A line with a good `crc`
    is never cut. Nothing is ever skipped silently.
- **Compatibility:** unknown kinds are skipped by the fold. A `v` newer than
  the manager supports opens read-only.
- **Size:** each line has a hard cap of 4 MiB, newline included. The
  adapter moves bodies above a smaller threshold into blobs.

| Kind | Fields | Written by | Rule |
|---|---|---|---|
| `session_created` | `workspace`, `role` (`root` or `child`), `host`, `parent` (child), `forked_from` (fork: `id`, `seq`) | manager | Always line 1; written with the first turn |
| `turn_started` | `turn` | host call; the manager assigns the number | Only when no turn is open |
| `item` | `turn`, `type`, `data`, `blobs` (optional hashes) | host, through `append_turn_piece` | Only inside an open turn; one line per completed piece, never per token; `type` is required, 1 to 32 of `a-z`, `0-9` and `_`, named by fx (D17); every blob named in `blobs` must already exist in the session |
| `compacted` | `turn` (inside a turn), `data` | host | Allowed at any time; a snapshot follows |
| `turn_committed` | `turn` | host | Ends the open turn |
| `turn_interrupted` | `turn`, `reason`: `cancel` or `failed` (host), `closed` or `crash` (manager) | host, or the manager on close or reopen | Ends the open turn (D21); the manager ends a turn that carries `turn_cancelling` with `cancel` (D108) |
| `turn_cancelling` | `turn` | host | Only inside an open turn, once per turn; the turn stays open and keeps taking items until its own end (D108) |
| `set` | `key` (`prefs`, `title`, `permissions`, `usage`, `workspace`, `language`), `value` | host | Allowed at any time; the newest per key wins; before the first turn it is held in memory |
| `child_spawned` | `child`, `work_id`, `data` (optional, at most 4 KiB) | host (parent) | A new spawn, or a new work id for a persistent child; refused while that child has unfinished work (D22) |
| `child_finished` | `child`, `work_id`, `outcome` (`ok`, `failed`, `cancelled`, `interrupted`, `lost`), `data` (optional, at most 4 KiB) | host, or the manager on parent reopen (`interrupted`, `lost`) | That work item is the child's unfinished one; hosts never write `lost` (D22) |
| `snapshot` | `covers_seq`, `state`, `compaction_offset` | manager, after each `compacted` and whenever ~64 KB of log was written since the previous snapshot | Derived cache, never needed for correctness; skipped, with a diagnostic, when the state does not fit in one line |
| `closed` | none | manager on `close()` | Marks a clean exit |

The values of `prefs`, `permissions` and `usage`, and every `data` payload,
are JSON whose shape fx owns. `title` and `workspace` are strings that the
manager also puts in the index, with line 1's workspace as `origin` (D113).
Token counters (input, output, cost) live
inside fx's `usage` value; the index and `fx sessions` do not list them
(D25).

### Fold (how state is computed)

| State field | Comes from |
|---|---|
| identity (`id`, `role`, `host`, `parent`, `forked_from`, initial `workspace`) | line 1 |
| `open_turn` | a `turn_started` with no end line yet |
| `open_turn_cancelling` | a `turn_cancelling` in the open turn (D108) |
| turn counts | end lines, split by committed or interrupted, and the ended turns that continue an earlier one (D111) |
| `last_interrupted` | newest `turn_interrupted`, with `reason` |
| `prefs`, `title`, `permissions`, `usage`, current `workspace`, `language` | newest `set` per key |
| `children` | one record per child, in first-spawn order, counting only lines after `forked_from.seq`: the newest `work_id`, whether that work is unfinished, the newest finished work's `outcome`, the newest `child_spawned` and `child_finished` `data`, and the seq of the child's newest line, which fx uses as a generation (D22) |
| `last_compaction_seq`, `compaction_offset` | newest `compacted` and its byte offset; fx's `data` may keep a tail of earlier lines, which the adapter reads back to |
| `open_inputs` | each `input_accepted` that no `input_delivered` or `input_withdrawn` names, with its seq and byte offset, and the newest accepted id; at most 256. A snapshot an older fx wrote has none: an open for writing folds them from the lines before it and writes the state back once (D114). Past the cap, or after a settle of an id no line accepted, the fold gives up on them and its snapshots say so (`open_inputs_unknown`), so readers scan the log, as before |
| `reports_from` | a line before which no work the host started is open and no report is owed, which the host keeps after it folds the report lines (D115); not folded from lines. A snapshot without it, a fork's copied one, or one whose place can't be read, reads the report lines from line 1 |
| `clean_exit` | the last line is `closed` |
| `last_seq` | last good line |
| `created_ms`, `updated_ms` | `ts` of line 1 and of the newest message, an item of a type the host names as one, else `created_ms`; 0 before the publish (D20, D110) |

A snapshot carries this state without the identity fields and the two
times: the session reads both from the log it opens and updates them on
every write, so they are not folded. Its
`compaction_offset` is a byte offset, and a fork's line 1 has a different
length, so a fork encodes each copied snapshot again from its own fold, with
the same `seq`; its open inputs' offsets are byte offsets too, so a fork's
fold doesn't know the open inputs of a copied snapshot. Folding from line 1 and folding from the newest snapshot must
give identical state (`ResumeSnapshot.tla`).

### API (the only boundary fx sees)

The manager is created once per process with
`init{root, backend: posix or js_host, diagnostics}`. `diagnostics` is an
optional callback (D14). It receives a typed event, with a kind, a session id
and numbers such as the bytes cut or the seq, for every repair or drop:
- a torn or bad-checksum final line cut;
- a session opened read-only after a damaged middle line;
- held settings discarded at a close before the first turn;
- an index self-heal;
- a rebuild sweep;
- a snapshot skipped because the state does not fit in one line;
- a converter skip or failure.

With no callback, the cost is one null check.

Thirteen operations:

```text
open(.new{workspace, role, parent, host, id})   -> Session   no disk I/O until the first turn; `id` for a child only (D34)
open(.resume{target, workspace, parent, host, lock_wait_ms})
                                                -> Session   Busy, NotFound, ChildSession, Corrupt, UnsupportedVersion
     target: id | .last (newest updated, any host) | .last_opened{host} (newest activity while that host had it open, D104)
     lock_wait_ms: this open's wait for the writer lock; unset uses the manager's (D38)
open(.fork{source, at_turn, workspace, host})   -> Session   new id at a turn boundary; NotFound, InvalidForkPoint
open(.import{id, workspace, role, parent, created_ts})
                                                -> Session   one-time v1 conversion only; Exists if the id is taken
append(session, events)                         -> last seq  InvalidTransition, SessionClosed, TooLarge, Io
put_blob(session, bytes)                        -> hash      returns once the blob is durable; InvalidTransition before the first turn, TooLarge, Io
state(session)                                  -> State     owned copy taken under the mutex, no I/O
read(id, from, direction, limit)                -> lines     lock-free; forward from a seq, or backward from the end
session.read(from, direction, limit)            -> lines     the open session's own log: no open; empty before the first turn; SessionClosed
get_blob(id, hash)                              -> bytes     NotFound
peek(id)                                        -> State     lock-free: line 1, the newest snapshot and the tail, as the catalog reads it (D37)
list(workspace or all, cursor, limit)           -> summaries reads the index only
close(session)                                               closed line, fsync, index, unlock
delete(id)                                                   Busy if open anywhere; removes owned children
```

- **Threads:** a `Session` is safe to use from any thread, and each call is
  atomic relative to the others on the same session.
- **Batches:** `append` writes a batch with one `write()`, and does an
  `fsync` before returning if the batch holds a durable-class event.
- **Child sessions:** resuming a child requires its `parent`; otherwise the
  result is ChildSession.
- **Host names:** `host` is one of `app`, `ask`, `acp`, `sdk` or `child`.
  `-c` maps to `.last_opened{host: app}`. `--resume last` maps to `.last`.

### fx mapping (the adapter's side)

The pre-wiring API check (2026-09-27) traced every host's persistence
through the API above. These rules live in `session_adapter.zig`, not in the
manager:
- **Item types and data:** each completed piece is one `item`, and its
  `data` comes from v1's piece codec (`encodeConversationFrame`,
  `src/core/session/session_event.zig` lines 439 to 482). The types are
  `user`, `assistant`, `tool_call`, `tool_result`, `steering`,
  `context_note` and `sent_rules` (D93), `runtime_context` (D94),
  `toolbox_menu` and `toolbox_noted` (D103), `model_call` (D96),
  `mcp_bridge_call` (D99), `cancelled_command` (D100), `subagent_started`
  (D101), `cancelled_wait` (D102), `opened_record` (D105), `turn_effort`
  (D106), `turn_end` (files
  and turn summary), `interruption` (reason detail, partial text, command
  refs, origin), `recovery`, `model_recovery` (a model request's recovery
  status, for reading the log), `workspace_capture` (D98) and `continues`.
- **Recovery:** the agent loop's checkpoint becomes a small `recovery` item
  (cause, action, tool state, attempts, route, partial text). The pieces it
  used to copy are already in the log (D10).
- **Continue (D23):** continuing an interrupted turn starts a new turn whose
  first item is `continues{turn}`; the adapter joins both turns when it
  rebuilds fx's history.
- **Turn endings:** an `interruption` item precedes `turn_interrupted`, whose
  reason is `cancel` or `failed` (D21).
- **Settings:** `set` replaces the whole value, so the adapter writes fx's
  merged preferences. `title` holds a JSON string; whether a title was
  generated or typed stays in fx's `prefs`.
- **Compaction:** `compacted.data` names the first turn fx keeps, which the
  adapter reads back to from `compaction_offset`, and how many of that
  turn's steps and steering messages the summary covers (D87).
- **Order:** `turn_started` comes before `put_blob`, which refuses earlier.
- **Subagents (D22):** names, the agent, the request fingerprint and failure
  text go in child `data`; a child's instructions go in the child's own
  `prefs`. fx checks its own rules (unique names, at most 256 children)
  under an in-process lock, which is enough because only the process holding
  the parent's flock can append to it. Unfinished work's message and
  root-user evidence stay in memory: v1 drops them on restart too
  (`child_state.zig` `interruptActive`), and the child's own log holds the
  message once its turn starts. A child's turn opens on disk when its work
  starts, as `Subagents.tla` `ChildStart` models, so the bodies its
  tools keep are blobs of a session on disk (D44);
  its pieces are written whole at its end, as v1's children are, while
  roots stream theirs (D28). A crash before that start leaves no log
  (`lost`); after it, the child's log keeps an open turn with no pieces,
  the parent's repair records the work `interrupted`, and replay skips the
  empty turn, so the child's history is its earlier turns. A child keeps no paused-response checkpoint (D31), so the
  child runner, like a v2 root, offers the orchestrator none. `lost`
  reaches the parent's model as `child_lost`, whose result says the
  message never ran and may be sent again (D33).
- **Usage:** the profile's usage-recovery marker stays fx's. For v2
  sessions it lives in `~/.fx/usage-recovery-v2/{id}`, apart from v1's
  folder. The adapter follows v1's rules around `set usage` (a durability
  point whose value carries a checkpoint time that only grows):
  - before a checkpoint that still owes the profile ledger, it writes the
    marker, unless one already covers the session and keeps its first time;
  - once a durable checkpoint owes nothing, it clears the marker.

  fx's usage recovery reads the v2 markers too. It takes the newest usage
  from the log without the lock, and trusts it only when the checkpoint's
  time is at least the marker's (D20, `Wiring.tla`).

  fx has since dropped its local usage ledger and these markers with it,
  so this item describes the design before that change, and `Wiring.tla`
  no longer models it (D85). `set usage` now holds the session's token
  totals, written after each reply (D92), and who billed each request
  (D121).
- **Checks the adapter keeps:** tool call and result pairing, and v1's
  per-piece size rules, before anything reaches `append`.

### Levels

```text
L4 api       the calls above, input validation, error mapping
L3 catalog   index.jsonl, .last and .last_opened, list, rebuild, self-heal
L2 session   fold, turn rules, open/resume/fork/import/close/delete, crash rules,
             snapshots, per-session mutex
L1 log       line framing and CRC32C, append, backward scan, read range, torn-tail cut, seq check
L0 storage   posix: open, positional write at the end, fsync, flock, mkdir, rename, link, unlink
             js-host: load, commit(expected revision), list, remove over the SDK sessionStore
```

Each level calls only the one below, and only L4 is public.

### Reuse Decision

Strategy: a new mechanism that replaces v1. The v1 patterns that fit are
reused as ideas; no v1 code is shared.

- **Extending v1 was rejected.** Extending `Store` and `LoadedWritableSession`
  (`src/core/session/session_log.zig:3207`) keeps the five-file state split
  and the per-host copies of the save logic.
- **Composing inside fx was rejected.** Merging the callbacks inside
  `src/core/app/app_session_runtime.zig` alone leaves `fx ask`, ACP and
  subagents on their own copies.
- **Reused as patterns:**
  - the event envelope from `session_event.zig::Envelope`;
  - the staged publish from `Root.startConversationSession`;
  - the bounded lock wait from `session_log.zig:27`;
  - fx's kebab-case flags and `FX_*` environment variables (`FX_MODEL`,
    `FX_PERMISSION_MODE`) for the switch (D26).
- **Reused unchanged:** the embedder `sessionStore` contract (`sdk/fx-sdk.js:922`).

### New Mechanism Justification

| Kind and name | Present requirement | Existing candidates inspected | Contract mismatch | Owner and lifecycle | Replaces/removes, or why coexistence is necessary |
|---|---|---|---|---|---|
| Module `session-manager` (L0 to L4) | One owner for session storage and the live-session lifecycle across all hosts | `session_store.zig::Store`, `session_log.zig::LoadedWritableSession`, `app_session_runtime.zig::Persistence` | State spans five files, the open turn is truncated on reopen, and nothing owns the live session | A host opens a Session per log; `close()` or process exit ends it | Coexists with v1 behind the switch, then replaces v1 |
| fx file `session_adapter.zig` | fx types become events; the persistence callbacks are implemented once | The four host copies in Repository Evidence | Each copy embeds host state and host-specific side effects | fx core; each host creates one adapter per open session | Replaces the four host copies |
| Callback `append_turn_piece` in `AgentRuntimeDeps` | Streaming each completed piece (D10) | `propagate_history_turn` (whole turn at the end), `recovery_checkpoint.set` (full rebuild at 13 boundaries) | The first arrives too late; the second is quadratic and misses pieces between checkpoints | Called by the agent loop; implemented by the adapter | Shrinks the recovery checkpoint to fx recovery details |
| Derived file `index.jsonl` | Listing and `.last` or `.last_opened` without opening every session | `session_catalog_cache.zig` (`.resume-catalog`), v1 `continue/` files | Keyed to stat fingerprints of v1 files; the remembered session lives in a separate file | Written by the manager on create, open, each turn's start, title, workspace or language change, close and delete; rebuilt by scanning logs | Replaces `.resume-catalog` and `continue/` |
| Folder `blobs/` per session | Large bodies kept out of the log and shared with forks through hard links | `result_store.zig`, `command_replay_store.zig`, the `images/` dir, `web_fetch_artifacts.zig` | Four stores with their own formats, and no fork rule | Written before the line that references it; removed with its session | Replaces those four stores (D6) |
| L0 `storage_js` | wasm persistence without changing the SDK (D9) | `js_host_session_store.zig` | It stores whole v1 state snapshots, not a log | Created by the wasm host profile; commits at durability points | Replaces `js_host_session_store.zig` |
| fx v1 converter | Carry v1 sessions into v2 under the same ids (D8) | `session_store.zig::migrateLegacyStorageOnly` | It migrates only between v1 formats | Converts a v1 family when it is first opened, or every family through `fx sessions convert` (D59, D61); writes through `open(.import)` | Kept with v1's read path, with no release set for its removal (D65) |

## Durable State And Schema

- **Source of truth:** `{id}/log.jsonl`, or the log bytes held by
  `sessionStore` on wasm. The index, snapshots and in-memory state are
  derived and can be rebuilt.
- **Write points:** every `append` is one positional `write()` at the end
  offset, which the writer knows because it holds the session flock. That
  survives an fx crash, because the bytes are already in the kernel. On wasm,
  lines not yet committed stay in memory.
- **Durability points** (a plain `fsync` on native; a `sessionStore` commit
  on wasm):
  - after a batch containing `turn_committed`, `turn_interrupted`,
    `turn_cancelling` (D108), `compacted` (D126), `set permissions`,
    `set moved_files`, `child_spawned` or `child_finished`, or `set usage`
    when no turn is open (`open_turn == null`, D126); in-turn `set usage`
    rides the next durability point (the usage-recovery marker that
    `Wiring.tla` modeled was removed in D85);
  - on `close()`;
  - on the first publish;
  - at the end of `open(.resume)` repair;
  - right before each model request of a turn leaves fx (`syncWritten`), so
    the prompt and the input lines it carries are durable before the model
    can have them, and a hard stop after the send loses nothing
    (`RULES.md` H1). `input_accepted` itself stays unsynced on the input
    path;
  - right before a step's tools run, after the batch that saves its calls
    as `tool_running` (D124).

  A blob is durable before `put_blob` returns: its file, then its folder
  entry. That is required because one log `fsync` makes every line already
  written durable, including a line another thread wrote after its own blob,
  so a blob cannot wait for the next durability point (`Fork.tla`
  `RefsExist`). Cost: two `fsync` calls per blob.
- **What a sync guarantees:** a synced line survives an fx crash and an OS
  crash (kernel panic or freeze) on every platform, and a power cut on Linux.
  - On macOS, a plain `fsync` can leave recent data in the drive's own cache,
    so a power cut can lose the newest synced lines.
  - In rare cases a power cut can also damage a line in the middle. Such
    damage is recent, so it lies in what open reads, and the checksum makes
    the session open read-only up to the last good line. Older damage (bit
    rot) is found by `read` and `verify`.
  - This is accepted by D3.
- **Acknowledged seq:** a `seq` is stable only after a durability point. After
  a machine crash, a line that was never synced can vanish and its `seq`
  number is handed out again (`SessionLog.tla`).
- **Publish (D2):** the first batch that contains `turn_started`, together
  with any held `set` lines, is written to `.tmp/{id}/log.jsonl` and synced.
  Then it's renamed to `{id}` and the parent directory is synced.
  - A visible session always has a durable first line (`Lifecycle.tla`).
  - A session that never starts a turn never touches the disk.
- **Restart:**
  - `open(.resume)` cuts a torn or bad-checksum final line.
  - It appends `turn_interrupted{reason: crash}` for an open turn, or
    `reason: cancel` when the turn carries `turn_cancelling` (D108), and
    `child_finished{interrupted or lost}` for unfinished children.
  - Then it syncs (`TurnLifecycle.tla`, `Subagents.tla`).
- **Versioning:** `v` is on every line, and only the manager writes it.
  Readers accept every version up to their own, skip unknown kinds, and open
  newer versions read-only.
  - Every line the manager writes has `v` 1 (`schema.first_version`), so
    every released fx reads every session it writes (RULES H2). A `compacted`
    line that leaves a turn in progress without its text, which the
    compactor's part records hold (`OpenTurn.last_part`), keeps a fixed
    marker as its text, so a turn an older fx saves from it says it is
    partial while the log keeps the whole turn
    (`tests/tla/compaction/OpenTurnParts.tla` `SavedTurnExactOrLabeled`).
  - The manager reads `v` 2 (`schema.version`). Development builds wrote it
    for a while, from the first such `compacted` line on, and its lines mean
    what lines of `v` 1 mean. An older fx refuses a session whose last lines
    have `v` 2 until two lines of `v` 1 follow them, since an open checks
    only the last two lines (`OpenTurnParts.tla` `OlderReads`).
  - A fork copies a line of `v` 2 as `v` 1, with a new checksum, so an older
    fx opens the fork. A fork, and a copy of a child, fails with
    `UnsupportedVersion` when a line of its source, before or after the
    fork point or the child's cut, has a version newer than the manager
    reads, as a resume does, so it never writes such a line again as a
    version it knows (`session.zig` `forkReads`, `forkReadsRest`).
- **Migration (D8, D16):** on every start with v2 as the default, during the
  one-release window, an fx background task converts every v1 session with
  at least one turn that isn't in v2 yet. It runs after startup and never on
  the startup path.
  - It uses `open(.import)` under the same id and keeps original timestamps
    and children.
  - It is crash-safe (staged in `.tmp`) and safe to rerun (Exists means
    skip).
  - A family's v1 folders are removed once its v2 copy is durable (D60),
    except one that keeps a file the conversion left out (D56, D62).
  - wasm v1 snapshots are converted the same way through `sessionStore`.
  - A session converted earlier and then continued in an old fx binary is
    not re-imported, because its id already exists; the newer turns stay
    only in the v1 copy.
  - v1 hosted terminal state moves to `~/.fx/terminal/{id}/` (D13, D56).
  - It skips `~/.fx/sessions/v2` itself, the v2 root (D19).
  - v1 event kinds map one to one: `user`, `assistant`, `tool_call`,
    `tool_result` and `steering` become `item` lines with that `type`;
    `turn_completed` becomes `turn_committed`, `interrupted` becomes
    `turn_interrupted`, and `context_checkpoint` becomes `compacted`.
- **Cleanup:**
  - `delete` renames `{id}` to `.trash/{id}`, appends an index tombstone, then
    removes it.
  - Rebuild removes stale `.tmp` and `.trash` entries.
  - An unreferenced blob goes away with its session.
  - When fx deletes a session, the adapter also removes
    `~/.fx/terminal/{session-id}/`, for its children too. Doctor removes any
    terminal folder whose session no longer exists (D13).

## Concurrency And Ordering

- **Between processes (native):** one exclusive `flock` on `{id}/lock`, held
  from open to close. A contender retries for up to 2 s on the monotonic
  clock, however long each sleep between tries lasts, then gets Busy; a
  resume may set its own wait, and fx's session picker and ACP's
  `session/load` and `session/resume` set none (D38, D109). The
  wait for `index.lock` is measured the same way (`lock_wait.zig`). The
  kernel releases the lock on process death (`WriterLock.tla`).
- **Between writers (wasm):** single-writer is optimistic. Every commit
  carries the expected revision, and a conflict makes that Session fail with
  Busy. This is not covered by `WriterLock.tla` (Design Risks).
- **Inside a process:**
  - one mutex per `Session` serializes seq assignment, validation, the write
    and the fold update;
  - the sync may run after the mutex is released, and the requesting
    call returns only after its own sync;
  - hosts call from any thread and take no locks.
- **Ordering:** file order is seq order, which is the order in which calls
  took the mutex.
- **Readers:** `read`, `get_blob`, `list` and `fork` take no session lock.
  They read up to the last complete, valid line; written bytes never change.
- **Index:** appends and rewrites hold `index.lock`, and every `open` appends
  an `opened` line (D11); a resume writes the whole entry instead, since its
  repair may move the workspace or interrupt a turn (D42). A new session
  counts as opened by the host that created it. The index is derived: when an index write fails after the
  session change it records succeeded, the change stands and the failure is
  reported once (`index_stale`); the next change or a rebuild fixes it.
- **Close:** `close()` takes the mutex, interrupts an open turn with
  `reason: closed`, appends `closed` and syncs. Later calls return
  SessionClosed.
- **Children:** each child is its own session. The child thread appends
  `child_finished` through the parent's Session, ordered by the parent's
  mutex. A child has at most one unfinished work item, so a spawn and a
  finish can never race for the same child (D22).

## Performance And Capacity

The workload is one interactive session: a few to hundreds of pieces per turn,
and up to hundreds of thousands of turns over a session's life.

The standalone module's ReleaseSafe benchmark measured every row through the
public API against a Zig replay of v1's I/O pattern on the same file system.
The figures are medians from 2026-09-27 on a Mac (APFS, SSD).
- The v1 replay follows v1's code:
  - one `fsync` per log frame (`session_log.zig:254`);
  - a temp-file rewrite with two syncs per side file (`io.zig:700`);
  - resume takes `session.lock`, writes `owner.live`, reads four side files
    and replays every event;
  - list parses `.resume-catalog` and checks seven stat fingerprints per
    session (`session_catalog_cache.zig`).
- Where v1 does more than the replay (authority and commit guards, the
  history cache, catalog rewrites), the replay leaves it out, so no gate is
  easier than v1 itself.
- A piece is a ~200-byte line; a turn is 32 pieces and 10 tool steps.

| Operation | v2 | v1 replay |
|---|---|---|
| Startup | no session I/O | a session created at startup |
| Append one piece | one `write()`, 1.9 µs | positional write plus `fsync`, 23.6 µs |
| End of turn | 32 writes plus one `fsync`, 0.12 ms | a sync per frame plus side-file rewrites, 3.4 ms |
| Permission change | one write plus one `fsync`, 24 µs | a `permissions.json` rewrite, 167 µs |
| Resume at 10 turns | 130 µs | 186 µs |
| Resume at 1K, 10K, 100K turns | 376, 390, 393 µs | 5.6, 53, 529 ms |
| Scrollback of 100 lines at 10 turns, in the open session | 30 µs | 83 µs to load the history |
| Scrollback of 100 lines at 1K, 10K, 100K turns | 126, 125, 124 µs | 5.5, 55, 548 ms to load the history |
| Read of 100 lines by id at 10 turns, a session not open (no gate) | 57 to 94 µs | 74 to 83 µs to load the history |
| List of 1K sessions | 4.0 ms | 6.7 ms |
| First page (50) of 1K sessions | 2.9 ms | 6.7 ms |
| Fork of a 1K-turn session at turn 500 | 1.7 ms | none; a raw durable copy of the prefix takes 0.07 ms |

- **Gate:** every row is at least as fast as v1, with no exceptions, and
  permission change and resume take at most 5 ms. Every row passes.
  - The thinnest gated margin is resume at 10 turns, where fixed costs
    dominate: 1.4x to 2.4x across runs. v2 opens the session folder without
    following symlinks, takes the flock, and records the open in the index.
  - Scrollback reads the open session through its handle (`session.read`),
    with no open per page: 2.6x to 2.9x at 10 turns, also under load.
  - Reading a session that is not open (`read(id)`, a picker preview)
    opens its folder and log without following symlinks for each page. At
    10 turns that is about v1's whole-history load (0.9x to 1.3x across
    runs, slower under heavy load). It is not a scrollback row and has no
    gate; from 1K turns on it is far faster than v1.
  - Fork has no v1 row. It parses every copied line to encode the fork's
    own snapshots, so it grows with the prefix; it is a rare user action.
- **Size independence:** from 1K to 100K turns, resume grows 5% and
  scrollback stays flat (the gate allows 3x); v1 grows 100x.
- **Where the time goes:** list is mostly parsing index lines, then one
  `stat` per listed session for self-heal. Resume is mostly checking and
  folding the tail after the newest snapshot.
- **Memory:** a sync allocates nothing. It asks the kernel to write pages
  already in the page cache, so it lowers kernel dirty memory.
  - On native, the manager holds no unsynced lines of its own, because each
    line goes to the kernel with one `write()`.
  - On wasm, lines stay in memory until the next commit, so at most one
    turn's worth.
  - Resume keeps only the folded state and the model context since the last
    compaction. The transcript is paged, never loaded whole as v1 does.
- **Tuning (D7):** resume at 100K turns by snapshot distance.

  | Distance | Resume | Snapshot lines |
  |---|---|---|
  | 16 KB | 0.27 ms | 1.0% |
  | 32 KB | 0.27 ms | 0.5% |
  | 64 KB | 0.42 ms | 0.3% |
  | 128 KB | 0.71 ms | 0.1% |
  | 256 KB | 1.20 ms | 0.07% |

  64 KB is the default. It resumes about three times faster than 256 KB,
  and it keeps snapshots a small share of the log even when the folded
  state (settings, children) is large; smaller distances gain little.

## Compatibility And Rollout

- **Phases:**
  - standalone first;
  - then side by side behind the switch;
  - then v2 by default, with the one-time conversion;
  - then v1 removed, keeping the converter and v1's read path (D65).
- **Mixed state:** v1 and v2 use separate roots, `~/.fx/sessions/{id}` and
  `~/.fx/sessions/v2/` (D19), and one process uses one backend.
- **Switch (D26):** `--sessions-v2` on `fx` and `fx ask`, or
  `FX_SESSIONS_V2=1` for any host, including ACP launched by an editor and
  the E2E suite. It was off by default. Subagents followed their parent's
  process, and the wasm build stayed on v1 until `storage_js` landed. D53
  removed the switch with v1.
- **Side files while the switch exists (D27):** per-session side folders
  (tool results, images, command logs, artifacts, background and terminal
  state) keep v1's layout under an fx-owned `~/.fx/session-files/{id}/`,
  removed with the session. The move to blobs (D6) and to
  `~/.fx/terminal/{id}/` (D13) happens before the default flips.
- **Rollback:**
  - Before the default flips, switching back to v1 hides v2 sessions but
    loses nothing.
  - After the conversion, a downgraded fx sees only the v1 folders a
    conversion did not remove (D60): the sessions not yet converted and
    those that keep a file the conversion left out (D56, D62). It sees nothing
    done in v2.
- **Removal condition:** none. The converter and v1's read path stay, so a
  user can open a v1 session after any number of releases (D65).

## Reliability And Recovery

| Left after a crash | Next open |
|---|---|
| Torn or bad-checksum final line | Cut, because it never counted |
| Bad-checksum line that open reads (line 1, the newest snapshot, or after it) | Read-only up to the last good line |
| Bad-checksum line before the newest snapshot | Open does not read it and stays writable; `read` stops there and reports the damage, `verify` finds it, and `recover` forks the good prefix |
| Open turn | `turn_interrupted{reason: crash}`; fx decides whether to offer "continue", which starts a new linked turn (D23) |
| Open turn with `turn_cancelling` | `turn_interrupted{reason: cancel}`; fx never continues it (D108) |
| No `closed` line | `clean_exit` is false |
| Lock | Already released by the kernel |
| Child spawned without a log | `child_finished{outcome: lost}`; a named child keeps its name, and its next message starts it fresh (D33) |
| Child with a log but no finish | `child_finished{outcome: interrupted}` |
| Orphan blob, `.tmp` or `.trash` entry | Harmless; removed by rebuild |
| A blob the log names is missing, or its bytes fail their hash | The session is damaged, as for a bad line: resume refuses (`InvalidSessionFormat` in fx), `verify` counts it, and `recover` forks up to the last turn before the first line that names it (D39) |
| Stale index | `list` and `resolve` recover missing entries from published folders and check stale entries against their logs (D107) |

- **Stickiness:** "ask after an unclean exit" is carried by the last
  interrupted turn's `reason: crash` until the user starts a new turn.
- **Diagnostics:**
  - `verify` scans a whole log: checksums, seq, and fold equivalence against
    the newest snapshot;
  - `rebuild` rewrites the index from the logs and sweeps `.tmp` and
    `.trash`;
  - fx doctor calls both.

## Decisions

Settled before the decision reviews:
- **Decision:** build standalone, prove it through the API only, then wire
  it into fx next to v1, then replace v1. **Why:**
  isolation and discipline. **Alternative:** build inside fx from day one,
  which would couple the design to v1 while it is changing.
- **Decision:** one append-only JSONL log per session, one module, an API-only
  boundary, compiled into fx. The microservice and JSON-schema ideas describe
  the discipline, not a process or call format. **Why:** one owner and one
  source of truth. **Alternative:** a separate process, which adds IPC,
  startup cost and a new failure mode.
- **Decision:** fork is part of the API. **Why:** fx offers `/fork`, and the
  log's one owner should make the copy.

Settled in the 2026-09-27 scope lock:
- **D1 Decision:** an unfinished turn gets `turn_interrupted{reason: crash}`
  on reopen and is never cut. **Why:** keeps the log append-only and removes
  `recovery.json` and `recovery.asked`. **Alternative:** truncate as v1 does,
  losing the partial turn.
- **D2 Decision:** a session folder is created at the first turn; earlier
  `set` lines are held in memory and written with it. **Why:** there are no
  empty sessions, no startup I/O and no delete-if-empty logic.
  **Alternative:** create at the first save of any kind, or at startup as v1
  does.
- **D3 Decision:** a plain `fsync` at durability points only, on every
  platform. There is no fsync per line, no `F_FULLFSYNC` and no background
  sync. Revised on 2026-09-27.
  **Why:** power loss is rare, and stronger syncing is not worth its cost.
  This is the simplest and fastest option, 0.12 ms per turn against the v1
  replay's 3.4 ms in the Zig benchmark (an earlier prototype measured
  0.13 ms and 7.1 ms), with v1's guarantee against fx and OS crashes.
  **Alternative:** `F_FULLFSYNC` at durability points (power-loss safe on
  macOS, about 4 ms per turn), or a background full sync after a plain
  `fsync`. The latter needs a sync thread and still loses turns already
  reported as saved.
- **D4 Decision:** a CRC32C field ends every line. **Why:** detects silent
  damage the way real journals do, and stays valid JSON. **Alternative:**
  newline, parse and seq only.
- **D5 Decision:** forks start only at turn boundaries, or turn 0.
  **Why:** a fork's log is clean from line 1. **Alternative:** any line,
  with an interrupted turn appended; deferred.
- **D6 Decision:** large bodies go through per-session blobs, hard-linked on
  fork, replacing fx's four stores. **Why:** one rule for large data, simple
  delete, forks that cannot break. **Alternative:** a shared store (reference
  counting and GC), or keeping fx's stores.
- **D7 Decision:** snapshots now, after each compaction and every ~64 KB
  (tuned by the benchmark; see Performance And Capacity). **Why:** resume
  cost is bounded like a filesystem checkpoint, and the transcript is paged
  on demand. **Alternative:** defer until measured.
- **D8 Decision:** a one-time background conversion of every v1 session, same
  ids, v1 files untouched, v1 reader deleted one release later. **Why:** one
  listing path and a clean v1 removal. **Alternative:** convert on first
  resume (two listing paths) or don't convert.
- **D9 Decision:** wasm persists through a JS-host L0 over the unchanged
  `sessionStore`. **Why:** embedders change nothing. **Alternative:** a new
  append-style SDK API, or dropping wasm persistence. **Superseded** by D63
  and the session sink (`src/core/session/session_sink.zig`): an app's store
  keeps the snapshot format, and each store, the native log, the libfx
  journal, and the snapshot store, keeps its own format behind one sink,
  with no v2 manager over the JS store.
- **D10 Decision:** each completed piece of a turn is appended as it happens,
  with no sync until the commit. **Why:** a crash keeps every finished piece,
  with no separate recovery snapshot. **Alternative:** one batch at commit, as
  v1 does.
- **D11 Decision:** `-c` stays distinct from `--resume last`, using host and
  open time in the index. Sessions tied on that time resolve as `list` sorts
  them (the smaller id first), so `--resume last` is the list's first entry.
  **Why:** keeps v1 behavior without a separate file, and the same state
  always resolves the same way. **Alternative:** merge both into "newest session".
- **D12 Decision:** the agent loop gains one callback, `append_turn_piece`.
  **Why:** the loop knows exactly when each piece completes, and it removes
  the quadratic full-turn rebuild. **Alternative:** diff recovery checkpoints
  in the adapter.

Settled in the second 2026-09-27 review:
- **D13 Decision:** hosted terminal state lives in an fx-owned
  `~/.fx/terminal/{session-id}/`, outside the manager. **Why:** it is mutable
  runtime state of live shells, not history. Unix keeps these apart
  (`/var/log` versus `/run` and `/var/lib/{service}`), and it keeps
  screen churn out of the log. **Alternative:** a manager-provided writable
  folder inside `{id}/` (breaks the boundary), or rewriting the terminal
  store as log events.
- **D14 Decision:** one optional diagnostics callback at manager init,
  forwarded by the adapter to `debug_trace`. **Why:** fx logs dropped user
  state, and a callback does that without importing fx; the SQLite
  log-callback pattern.
  **Alternative:** a separate manager log file, or repairs returned only in
  call results.
- **D15 Decision:** fx's session commands keep working with v2 meanings.
  `recover` forks at the last good turn and leaves the source untouched.
  `migrate` (hidden) runs the conversion and is removed with v1. List, show
  and doctor map to `list`, `read`, `verify` and `rebuild`. **Why:** keeps
  v1's promise for damaged sessions, reusing fork. **Alternative:** drop
  `recover` and `migrate`.
- **D16 Decision** (amends D8): the converter reruns on every v2 start during
  the one-release window, skipping ids already in v2. **Why:** older fx
  binaries on PATH can create v1 sessions after the first run.
  **Alternative:** a one-time run.
- **D17 Decision:** every `item` carries a required `type`, a short name fx
  chooses (`user`, `assistant`, `tool_call`, `tool_result`, `steering`, and
  any later ones). The manager checks only its form (1 to 32 of `a-z`, `0-9`
  and `_`), stores it, and returns it from `read`; it never interprets it
  and keeps no list of allowed names, like a file extension the filesystem
  stores but never opens. **Why:** logs stay readable with `jq` and `grep`,
  readers can filter without parsing fx's `data`, and the converter keeps
  v1's kinds by name, while fx still adds a type with no manager change.
  **Alternative:** the type only inside
  `data`, or one manager-owned kind per message type with ordering rules
  (which ties the manager to the agent's message model).
- **D18 Decision:** the conversation language is a `set` key, `language`, a
  JSON string of 1 to 24 bytes such as `"es"` or `"und-Latn"`, and the
  index lists it next to the title. **Why:** `fx sessions` prints each
  session's language in text and JSON (`src/core/output/output_contracts.zig`
  lines 978 to 996 and 1098), and `list` reads the index only.
  **Alternative:** the adapter opens every listed
  session to read it (slow), or `fx sessions` drops the language.
- **D19 Decision:** the v2 root is `~/.fx/sessions/v2/`, inside v1's
  sessions folder, so every session stays under `~/.fx/sessions/`.
  - v1 treats every folder there whose name is a valid id as a session
    (`src/core/session/session_store.zig` lines 385 to 387, and the doctor
    scan at lines 2549 to 2555). fx skips `v2` there, as it already skips
    `latest`, once v2 is wired in; the converter skips it too.
  - Installed older fx versions never learn the rule. Their `fx doctor`
    reports a harmless `session v2: canonical_state_invalid`. No v1 path was
    found that deletes or rewrites the folder: doctor cleanup never runs on
    it, and legacy migration works on one named session at a time.
  - Removing `~/.fx/sessions` by hand removes v2 sessions too.
  - The path is permanent; moving to plain `~/.fx/sessions/` after v1 is
    gone would be another migration.
  - The manager creates missing parent folders `0700`, like its own.
  **Alternative:** `~/.fx/sessions-v2/`, which v1 never looks inside.

Settled in the 2026-09-27 pre-wiring API check:
- **D20 Decision:** `State` carries `created_ms` and `updated_ms`, the `ts`
  of line 1 and of the newest line (0 before the first turn), and the index
  records the same `updated_ms` instead of the clock at the index write.
  **Why:** ACP's load and usage recovery need both on resume
  (`src/acp/sessions.zig` lines 669 to 679, and fx's usage recovery, since
  removed), and a converted
  session keeps its original times in the list rather than the conversion
  time. **Alternative:** the adapter looks the session up in `list`.
  `updated_ms` now counts only activity lines (D104), and since D110 only
  messages.
- **D21 Decision:** a host may end a turn with `reason: failed` as well as
  `cancel`. **Why:** fx ends turns both ways
  (`src/core/shared/types.zig` lines 2243 to 2246), and recording a failure
  as a cancel would make `last_interrupted` wrong. TurnLifecycle treats
  every reason as one interrupt, so the spec is unchanged.
  **Alternative:** only `cancel`, with the difference kept in fx's data.
- **D22 Decision:** the parent's log owns all subagent state.
  `child_spawned` and `child_finished` carry optional fx `data` (at most
  4 KiB), `cancelled` joins the outcomes, a child has at most one unfinished
  work item, and `State.children` lists every child with its newest work,
  outcome, data and seq. **Why:** fx needs the whole list, not only running
  work, to continue a named child, detect replaced work and report status
  (`src/core/subagent/child_state.zig` `Kind`, `Phase`, and `Outcome`), and this removes
  `children.json` without a second owner. **Alternative:** keep
  `children.json` next to v2 for now, which gives the same state two owners.
- **D23 Decision:** "continue" after an interrupted turn starts a new turn
  that links back to it; D1 stands and the manager never reopens an ended
  turn. **Why:** no manager or spec change, and the log stays append-only.
  **Alternative:** let a crashed turn stay open until fx decides, which
  changes D1 and TurnLifecycle.
- **D24 Decision:** an ACP session that never gets a prompt is never written
  (D2 applies to every host); loading its id after a restart returns
  NotFound. **Why:** it holds nothing to lose, and no empty folders appear.
  **Alternative:** write every ACP session at creation as v1 does.
- **D25 Decision:** token counters stay inside fx's `usage` value and are
  not added to the index or `fx sessions`. **Why:** the list does not show
  them today. **Alternative:** index them for the list.

Settled when wiring started (2026-09-27):
- **D26 Decision:** the switch is `--sessions-v2` plus `FX_SESSIONS_V2=1`,
  off by default, instead of a runtime-profile capability flag. **Why:** a flag
  opts one run in from the command line, and editors that launch ACP can only
  set the environment. **Alternative:** a flag only, which leaves ACP and
  the E2E suite out.
- **D27 Decision:** until the default flips, v2 sessions keep side files in
  v1's layout under `~/.fx/session-files/{id}/`, a temporary deviation from
  D6 and D13. **Why:** wiring and dogfooding can start without first
  rewriting four stores and the terminal store. **Alternative:** move to
  blobs and `~/.fx/terminal/` before any wiring.

Settled after the first fault-injection runs (2026-09-27):
- **D28 Decision:** a tool call is saved before it runs, as a
  `tool_running` item with no result yet. On resume, each such call that
  the turn does not already hold gets a failed result, telling the model
  the tool was running when fx stopped and may have partly run. The result
  is derived from the log on every resume, never written, and only for a
  turn fx did not finish itself; a turn fx ended (a cancel) keeps what fx
  saved. **Why:** the model never gets an unpaired call, and it knows a
  side effect is uncertain. **Alternative:** v1's behavior, where the
  running call is lost with its turn.
- **D29 Decision:** I/O failures keep their kind across the API:
  `NoSpaceLeft`, `AccessDenied`, `ReadOnlyFileSystem` and `FileTooBig` join
  `Io` in the manager's error sets, and fx shows them as v1 does. The
  failed write or sync itself reports its cause; the session is then
  failed, and later calls on it report that same cause (D40). **Why:** a
  full disk or a read-only folder shows its cause. **Alternative:** `Io`
  alone.
- **D30 Decision:** a new session that was renamed but never prompted is
  not kept (D2). **Why:** it holds no conversation. **Alternative:** save it
  on rename, as v1 keeps it.
- **D31 Decision:** while dogfooding, v2 does not store v1's paused-response
  checkpoint behind `--continue-recovery`; an interrupted turn comes back
  with the pieces saved so far. Revisit before the flip. **Alternative:**
  port the checkpoint now.

Settled while wiring ACP (2026-09-27):
- **D32 Decision:** the transcript shown on resume and on an ACP load
  lists every saved turn, as v1's does, while the model's history still
  starts at the newest compaction. The adapter reads the whole log for it,
  one turn and one page in memory at a time, and must stay at least as
  fast as v1's full history load. `fx session {id}` lists every saved turn
  as well, with each compaction's summary where its line sits in the log,
  counted as v1's archive counts it: the turns before it, and its place
  among the compactions. **Why:** a compaction must not hide old turns
  from the person reading them. **Alternative:** show the summary and the
  turns after it.
- **D33 Decision:** a named child whose first message was `lost` keeps its
  name. The lost message's result tells the parent it was lost, and the
  next message to that name is new work for the same child, whose log is
  created by that work's first turn (`Subagents.tla` already allows
  this). Nothing is resent on its own. **Why:** the parent decides whether
  to resend, so no work runs twice. **Alternative:** refuse the name, or
  resend the lost message on reopen.
- **D34 Decision:** fx chooses a child's id and names it in the parent's
  `child_spawned` before the child exists; `open(.new)` takes that id for
  a child session only, with no disk I/O. A child with no log yet keeps its
  id, and its first turn creates the log under it (`Subagents.tla`
  `ChildStart`); a taken id fails that turn's append, because the publish
  rename never replaces a folder. A lost named child's instructions (kept
  in its own `prefs`) are lost with it; the parent's log still holds the
  call that gave them. **Why:** D33 and v1's flow need an id that exists
  before the log. **Alternative:** a fresh id per attempt, which gives one
  name several children.

Settled while wiring side files, `fx sessions` and doctor (2026-09-28):
- **D35 Decision:** with v2 on, `fx session migrate` refuses with a clear
  message that it applies to v1 storage until the v1-to-v2 converter
  lands; it touches no v1 file. **Why:** one backend per
  process (D26), and the converter is its own step. **Alternative:** build
  the converter now, or run v1's migration from a v2 process.
- **D36 Decision:** with v2 on, `fx doctor` verifies up to 64 sessions,
  v1's bound, says when it stopped early, and reports damage. It finds
  only side folders whose session is gone (D27) and removes them only
  with `fx doctor --fix`; without it, doctor says how many `--fix` would
  remove. A folder changed in the last 24 hours stays: a new session keeps side files
  (an attached image) before its first turn creates its log, so a young
  folder may still have an owner. It rebuilds nothing
  and forks nothing; `fx session recover` stays the way to salvage a
  damaged session. **Why:** doctor stays safe to run at any time.
  **Alternative:** report only, or also rebuild and repair.
- **D37 Decision:** `peek(id)` returns a saved session's state and identity
  without its lock, folded as the catalog folds it (line 1, the newest
  snapshot, the tail); a torn tail is left as it is, and a child needs no
  parent to be read. `fx session {id}` and doctor read through it and
  `read`, never through a writable open. **Why:** a read-only command must
  not take the writer lock or repair anything. **Alternative:** rebuild
  the state in fx from `read` pages, a second fold that could drift. No
  TLA+ change: it reads, as `list` does.

Settled on 2026-09-28:
- **D38 Decision:** a resume may set how long it waits for the writer lock
  (`lock_wait_ms` on `open(.resume)`); unset keeps the manager's 2 s. fx's
  session picker waits for none, as v1's picker does (its
  `session_lock_deadline_ms = 0`), so a session open in another fx shows
  as busy at once instead of freezing the app for 2 s; every other resume
  keeps the 2 s. **Why:** v1's picker contract; found by v1's `tui-resume`
  contention test under v2. **Alternative:** one wait per manager, which
  either freezes the picker or drops the 2 s other resumes rely on. No
  TLA+ change: `WriterLock.tla` models Busy as `Open` being disabled while
  the lock is held, and how long a contender retries is outside it.
- **D39 Decision:** a blob the log names that is missing, or whose bytes
  fail their hash, damages the session the way a bad line does. Replay
  fails with Corrupt (fx: "saved session is unreadable", never "not
  found"); `verify` reports how many such blobs it met (doctor shows the
  session as damaged); a fork copies only lines whose blobs are present
  and whole, so `.last_good` ends before the first turn that names a bad
  one and a `.turn` fork past it is refused. **Why:** found by the
  fault matrix: resume said NotFound for a session that exists, doctor
  said ok, and a recover copy would have named the same missing blob.
  **Alternative:** show the piece as unavailable and resume anyway, as fx
  does for a missing image; rejected because a blob holds a turn's own
  text, which the model would then silently lose. `Fork.tla` gains
  `Lose`, and `RefsExist` now allows a missing reference only in the
  session that lost it.
- **D40 Decision:** a failed session keeps the cause of the write or sync
  that failed it, including a sync that failed on another thread and the
  first turn's publish, and every later call on it reports that cause
  instead of `Io`. **Why:** found by the fault matrix: fx reports a
  failed streamed write only at the turn's commit, so the same full disk
  read "FileTooBig" on one run and "Io" on another; the fault grid later
  found a new session in a read-only folder reading "Io". **Alternative:** keep `Io` and have every fx host
  remember the first error itself. No TLA+ change: the specs model a
  session going down, not the name of the error. D117 lets one more line
  through a session that a full disk failed cleanly: the open turn's
  cancel mark.
- **D41 Decision:** a host switching sessions may open the next session
  before it closes the current one. ACP creates or loads the next session
  first and closes the current one only once the next is ready, so a
  failed switch leaves the current session in place. While a switch is
  pending, the current session's turn may still end and its children may
  still finish, but no turn or child starts; the current session closes
  only after its children are joined, which the switch stops first
  (D97), and closing the next one instead abandons the switch. **Why:** found by the trace check of `Wiring`:
  every ACP switch in the E2E runs opened the next session first, which
  the spec's single session slot did not allow. **Alternative:** close the
  current session first, which leaves ACP without a session when the next
  one fails to open. `Wiring.tla` gains `next`, the session being
  switched to.
- **D42 Decision:** a resume rewrites the session's index entry instead of
  appending only an `opened` line. Since D104 the entry credits the resuming
  host only once it works in the session.
  **Why:** found while porting ACP's load `cwd`: a resume from another
  workspace records `set workspace` in the log, but `list` kept the old
  workspace until the session closed, so `session/list` and `fx sessions`
  showed a moved session under the folder it left; a repaired open turn
  left the turn count stale the same way. **Alternative:** write the entry
  only when the repair changed the listing, which saves one index line per
  resume but needs the repair to report what it wrote. `Catalog.tla`
  gains `Refresh`, a put for a live, indexed session, which the title,
  workspace and language updates already wrote.
- **D43 Decision:** an ACP session on v2 keeps the client system prompt and
  its MCP tool identities in its side folder, through the
  `SessionChildCapability` v1 uses, and `session/new` and `session/load`
  take the request's `cwd` as v1 does. The prompt is written at
  `session/new`, as on v1; closing a session that never got a prompt
  removes its side folder, and doctor sweeps one that a crash leaves
  (D36). **Why:** fx's ACP gained these while v2 was being built; without
  them a v2 session silently lost the client's instructions and its replay
  detail, and started in the process folder. **Alternative:** hold the
  prompt in memory until the first turn, which keeps D24 exact but loses
  the prompt when the side write fails after that turn commits. No TLA+
  change: side files are outside the specs.

Settled while moving off the side folder (2026-10-01):
- **D44 Decision:** a v2 session's large bodies are blobs of that session,
  realizing D6 for fx's stores: tool results and tool images, command
  replay and web-fetch downloads (an edit's diff stays inside its item, as
  v2 already keeps it). Each handle keeps its store's
  prefix and extension, and its name is the body's full 64-hex hash: a
  tool result is `result-`, the hash and `.txt`, and a command's output is
  `fx-command-replay-`, the hash and `.bin`, so no name
  index exists and `read_tool_result` still tells text, images and command
  output apart. All of a session's blobs are found by hash alone, so each
  store reads only handles with its own prefix and reports any other as not
  found, as v1's separate folders did; otherwise the result store would
  page a command's replay as raw frames. Every blob is listed on an item of the turn that stored it;
  one stored outside a turn is listed on the next item the session writes
  (only the move's own setting lists blobs, D47). A body is stored only
  while the session is on disk: the adapter opens the turn before it
  stores one itself, and a subagent child opens its turn when it starts,
  as the hosts that stream a turn already do. The store modules keep their callers: the session's
  `SessionChildCapability` gains a blob backend on v2 that puts and gets
  whole bodies, and only the stores and the two direct readers of replay
  files change. A command's output streams to a temporary file outside the
  session while it runs and becomes a blob when it is kept, copied from
  that file by `Session.putBlobFile` so it is never whole in memory; output
  that is never kept goes with the file. A command's own log files, which
  its process writes directly, stay in the temporary folder fx uses when no
  session is open. Prompt images are captured before the
  session is on disk, where no blob can be written, so they are saved
  inside the user's item, as libfx saves them; a large item is a blob
  already. D89 saves them as blobs when their turn starts. fx's own size
  limits stay where they are. **Why:** one folder per session,
  forks that hard-link instead of copying, no orphan side folders, and
  content addressing that makes a stored body unforgeable. **Alternative:**
  keep today's handle names with an index from name to blob, which grows
  with every stored result.
- **D45 Decision:** a v2 session's hosted terminal state lives in
  `~/.fx/terminal/{id}/` (D13). Deleting the session removes it, `fx
  session recover` copies it as it copied side files, and doctor removes a
  terminal folder whose session is gone and that is more than a day old
  (as D36). **Why:** live shell state is not history, and it no longer
  depends on the side folder. **Alternative:** keep it in the side folder.
- **D46 Decision:** the manager gains two setting keys, `client_prompt` and
  `tool_identities`, whose values are fx's JSON. fx writes each only when it
  changes, at most 64 KiB and 1,024 entries, well under a line. This
  replaces D43's side files. **Why:** both are small session settings, and
  the side folder goes away. **Alternative:** one generic host key, where a
  new tool identity would rewrite the client prompt too.
- **D47 Decision:** an older v2 session moves to this layout on its first
  writable open. fx puts each side body its log names as a blob, and the map
  from each old handle to its hash as one more blob, then writes one batch:
  `set moved_files`, whose value names the map blob and whose line lists
  every moved blob, plus the two settings from the old files. The map stays
  out of snapshots, which repeat every setting's value. It then
  renames the terminal folder and removes the side folder. Each step can be
  repeated, so a crash at any point redoes the move on the next open, and an
  old handle resolves through the map. A read-only view of a session not
  moved yet, such as `fx session {id}`, reads its side files as today; that
  read path goes with v1. The manager lets a `set` line list
  blobs, outside a turn, under the same rule as an item: each exists before
  the line, a fork hard-links them, and verify checks them. **Why:**
  teammates' sessions keep working with no permanent dual path, since an old
  handle resolves through one map. **Alternative:** read both layouts until
  v1 is removed, or treat old bodies as unavailable.
- **D48 Decision:** with D44 to D47 a v2 session never creates
  `~/.fx/session-files/{id}`; D27 is retired. Doctor still removes leftover
  side folders. `Fork.tla` gains `set` lines with blobs, and
  `MoveSideFiles.tla` models the move under crashes.
- **D49 Decision:** a web-fetch download is a blob, and the model opens it
  by path with its own tools, so the manager gives the path of a durable
  blob (`Manager.blobPath`) after checking it exists. Blob files are
  written read-only (`0400`), so a tool cannot change one by accident; a
  fork's hard link shares that mode. The path stays valid after resume,
  and `getBlob` still checks the bytes against the name. **Why:** one copy
  that outlives the process, and the model's tools work unchanged.
  **Alternative:** a temporary copy that goes when fx exits, or plain files
  in a downloads folder outside the session, which forks do not carry.
  No TLA+ change: a blob is never rewritten in any spec.

Settled after main's new compactor landed (2026-10-01):
- **D50 Decision:** fx's compactor keeps its records (each compacted tool
  call, turn and folded earlier compaction, as `compacted-T12.txt`,
  `compacted-M12.txt` and `compacted-L1.txt`) in a named store it can
  write, replace, list and read. On v2 each record is a blob, and one
  `set compaction_records` setting names a blob holding the map from
  record name to blob, as `moved_files` does (D47). The adapter writes
  that setting with the session's next batch, listing the map and the
  records added since the last one, so the compaction line that cites them
  never lands without them: the log keeps a prefix, so the setting needs
  no sync of its own. A moved session's old records, under
  `tool-results/` in its move map, are listed and read too; a newer record
  of the same name wins. **Why:** v2 has no side folder (D48), and a map
  in a blob keeps snapshots small. **Alternative:** rebuild records from
  the log, which copies the compactor's format into fx's session code, or
  a side folder kept only for records, which D48 rules out. `Fork.tla`
  `SetBlob` now lists a blob inside a turn as well as outside it, since
  compaction runs mid-turn; such a setting is checked as an item is.
  Writes of one session run one at a time, so a subagent's finish line
  written during main's compaction never lists the same records again
  (`tests/tla/session/SessionWrite.tla`).

Settled after the first dogfood finding (2026-10-01):
- **D51 Decision:** the message that issues running calls keeps its text
  with them. In the batch that first saves a step's calls as running
  (D28), one `assistant_running` item holds that message's text; a step
  with no text writes none. Replay uses it only when it answers running
  calls after a crash: the repaired step carries that text, so the
  transcript and the next request show what fx showed before it stopped.
  A finished assistant piece clears it, so text that an earlier step
  finished with never lands on a later one. The provider replay stays
  out: it binds to every call of its message, and a repaired step may
  hold only some of them, so it is dropped as fx drops any replay whose
  calls changed. **Why:** fx had shown the text, the model had sent it,
  and v1 keeps it; without it the plan for an interrupted command is
  gone. **Alternative:** stream the assistant piece early, which makes
  the finished step's prefix match depend on every later change to that
  message. No TLA+ change: the item rides in D28's batch, and no spec
  models fx's items.

Settled after the second dogfood finding (2026-10-02):
- **D52 Decision:** a session's title comes from its first prompt even
  when a crash took its first turn. A new session still writes the title
  its first prompt gives with its first turn end. A resumed host session
  with no stored title keeps the title v1's listing derives from its
  restored history (the first usable prompt, an interrupted turn's
  included) and writes it with its next turn end; later turns leave it.
  A child stays as before. The app's title generation keeps
  its gate (an untitled session with no history), so a crash-recovered
  session gets the prompt title, not a generated one. **Why:** v2 keeps
  the crashed prompt, so the old rule (only a session started in this
  process names itself) left such a session untitled for good, while the
  app already shows that prompt as its title on resume. **Alternative:**
  also generate a title on the first prompt after resume, as v1 does
  because it drops the crashed turn; that changes the app's title gate and
  resume title cache, which v1 shares. No TLA+ change: a title is a
  setting no spec reads.

Settled for making v2 the only store (2026-10-02):
- **D53 Decision:** v2 becomes the only session store, and the switch goes:
  `--sessions-v2` and `FX_SESSIONS_V2` are removed, not kept as no-ops.
  **Why:** a no-op flag is dead code, and every host keeps one path.
  **Alternative:** accept the flag silently for one release.
- **D54 Decision:** v1's paused-response recovery is removed:
  `fx ask --continue-recovery`, the app's offer to continue an interrupted
  reply, and the recovery checkpoint files (`recovery.json`,
  `recovery.asked`, `owner.live`). This settles D31. v2's interrupted turns
  and running-call repair (D1, D28, D51) stay. The orchestrator's
  checkpoint save also streams v2's finished pieces, so only its
  full-turn rebuild goes. **Why:** v2 keeps every finished piece already,
  and the checkpoint is a second recovery path. **Alternative:** port the
  checkpoint to v2.
- **D55 Decision (amends D8 and D16):** the converter comes first, on v1's
  existing read path, and v1 is removed after it, except that read path.
  On every start, the new build imports each v1 session v2 does not hold,
  once per id, keeping its id: a family, the root and the children in its
  registry, under the v1 lock of every member, staged and then published
  children first. A busy family is skipped and retried on a later start;
  crash leftovers are swept before an import. A v1 session that changes
  after its import is not imported again, and the converter never writes
  a v1 file. A fresh v2 session never takes the id of a live v1 session
  (R1). `V1Conversion.tla` models this with older builds still
  writing v1. **Why:** no window where the new build hides a user's v1
  sessions, and no v1 reader written twice. **Alternative:** remove v1
  first and write a fresh read-only importer; or re-import a v1 session
  whose v2 copy got no new turn, which needs a stored fingerprint.

Confirmed for the converter and the removal (2026-10-02;
D59 replaces D55's import at start with conversion on open):
- **D56 Decision:** besides the conversation and state, the converter
  carries what a user would otherwise lose: side files as blobs with old
  handles mapped as D47 maps them; ACP client prompts and tool identities
  as D46's settings; hosted terminal state into `~/.fx/terminal/{id}`
  (D45), whatever its folders' modes, as v1 made each private when it
  opened it, while an entry the copy can't take (a link, a FIFO, a file
  that does not open, or nesting deeper than 8 folders) is left out and
  named, and the member's v1 folder keeps it, as D62 keeps a side file
  (2026-10-19); `-c`'s remembered app session as v2's last-opened when v2 has
  none; and a `recovery.json` open turn as an interrupted turn with its
  saved pieces (D1), exactly when v1 would show it: v1 drops a checkpoint
  whose turn is not open in its log. It carried unsettled usage markers
  too until fx dropped its usage ledger; it now carries no usage, and
  leaves v1's usage files in place, ignored, as fx does. **Why:** each is
  state a v1 session holds outside `session.json` and its event log.
  **Alternative:** convert the conversation only.
- **D57 Decision:** v1 is removed in one step after the converter ships:
  the writer, store, listing, catalog, migration, recovery and every
  host branch, leaving only the converter's read path. One release later
  the converter and that path go too (D8); D65 keeps them. wasm and
  libfx persistence is decided separately and blocks only the JS-host
  snapshot store and the codec parts it needs. **Why:** each release
  ships one store and no unused code. **Alternative:** remove v1 module
  by module across several releases.

Settled for `/fork` (2026-10-02):
- **D58 Decision:** `/fork` in the interactive app opens a menu
  of the session's prompts, oldest at the top and the newest selected,
  each shown up to three lines and then `…`. Picking one forks the
  session before that prompt: the manager's `open(.fork)` copies the log
  to the end of the previous turn under a new id and hard-links the
  blobs (D5), so the source is never written. The app switches to the
  fork as a resume does, opening it before it closes the source (D41),
  writes `Resume the original session with:` and, on the line below,
  `fx --resume` and the source's id after the replayed turns, so they stay
  in view however long the session is, and puts the prompt back in the
  input box. The fork's title
  is the source's with ` (fork)` once. `/fork` waits for a running turn
  to end. (Until D53 removed the switch, the line named `--sessions-v2`
  and `/fork` refused without it.)
  Subagent children and hosted terminals stay with the source, since the
  fold counts children only after a fork point; since D97, the fork can
  take a copy of each child. The adapter adds two
  calls: `forkPoints`, each turn's prompt and number, and
  `fork(before_turn, …)`. **Why:** the manager already forks at turn
  boundaries, so the feature adds no format and no new way to write a
  log. **Alternative:** fork after the chosen turn's reply; or copy the
  log in fx instead of the manager. `Fork.tla` models the manager's fork
  at a boundary with blob links. `Wiring.tla` gains `Fork`:
  between turns, also while a child of the source runs, which the switch
  then stops (D97), a session that never existed
  becomes the one to switch to, and the source is not written
  (`ForkIsNewSession`, `ForkLeavesSource`, `ForkBetweenTurns`).
  `trace/check_wiring_traces.py` checks the `wiring` traces of `/fork`
  runs against `Wiring`, and `trace/check_saved_logs.py` checks each
  saved log against `TurnLifecycle` and, for a fork,
  `trace/ForkLog.tla`, which accepts only a copy that is the source's
  first lines byte for byte, ending at a turn boundary.

Settled for the converter (2026-10-06):
- **D59 Decision (amends D55 and D57):** a v1 session converts when it
  is opened, not at start. Every open (the app's resume, `-c`, the
  picker and `/resume`, `fx ask`, ACP `session/load`) goes through one
  function: it opens the v2 copy, or converts the family (the root and
  the children in its registry, from one v1 state) and then opens it.
  Start scans nothing. Listing shows v1 sessions not yet converted next
  to v2 ones, v2 winning on an id (D60 dropped a rule for v2 deletions);
  listing never converts. A conversion stages the family, writes it with one
  fsync, publishes the children first, and ends with a snapshot so the
  open after it takes the fast path; the manager gains this staged
  import, since an import today syncs every batch. A busy v1 session is
  refused as busy; an unreadable one is refused with the reason, its v1
  files untouched and nothing half converted. Later v1 writes by an
  older build are ignored (as D55). A dim line says it is converting
  only when it takes longer than about 150 ms. A convert-all command
  ships with it, for sessions never opened before the converter goes.
  Budget: convert plus open, p95 under 50 ms for sessions up to 1K
  turns and under 200 ms at 10K turns, on a corpus of real v1 sessions,
  gated by a benchmark. In the manager an import holds every batch, its
  turns included, framed behind line 1 until `publishImport`, which
  writes them through the first turn's staged publish: one write and one
  fsync of the log, a folder fsync, the rename, a root fsync. Its blobs
  go to `.tmp/{id}/blobs` first, and an abandoned import leaves only that
  folder, which the next attempt clears. Batches keep their original
  times until a host appends after the publish. The standalone benchmark: 1K
  turns import in 1.91 ms and 10K in 16.24 ms, half of each budget being
  the ceiling. **Why:** no start cost and no background work; a session
  pays once, when it is used. **Alternative:** the background import on
  every start, as D55 first had it.
- **D60 Decision (amends D55 and D59; 2026-10-07):** once a
  family's v2 copy is published and durable, the converter deletes the
  family's v1 folders one by one while it still holds their v1 locks, so
  a v1 session is kept once, not twice. Each folder is first renamed out
  of v1's root into a trash folder neither store lists, so it disappears
  in one step, then removed; a later conversion empties that trash. Each v2 member records the fingerprint
  of the v1 version it copied. A v1 folder left behind (a crash between
  the publish and the delete, or a delete the file system refused) is
  deleted by a later open of that session only while its fingerprint
  still matches; one an older build changed since is left alone, and
  its later writes are ignored as D59 says. A refused delete does not
  fail the open. Older fx versions no longer see a converted session.
  With the v1 copy gone, a v2 deletion cannot bring it back, so D59's
  rule that a v2 deletion hides a v1 id goes: no host deletes a v2
  session, and nothing would exercise it. **Why:** a converted session
  should not take its space twice. **Alternative:** keep the v1 copy
  until the converter is removed, or delete only from `fx sessions
  convert`.
- **D61 Decision (2026-10-07, on questions left open when the converter
  was designed):** sessions in v1's older formats (schema 3 and legacy, about
  82% of a real profile) convert too, through v1's older reader; a slow
  one shows the slow notice. So do v1 folders an old release left
  world-readable (0755), which today's v1 refuses: others could only read
  them, the v2 copy is private, and the readable v1 copy is deleted. A
  member folder others can write, or one with a file or folder directly
  in it or directly in its `subagent` folder that others can write (its
  `session.json`, `events.jsonl`, `permissions.json`, lock file,
  `subagent` folder, `children.json`, relationship index and child
  markers, and side folders), is not taken (2026-11-16): those files have
  no digest, so fx could not tell a change from what it saved. Every
  command gives the same reason: what others can write ("its folder" or
  the entry's name, written terminal-safe), for a subagent's folder its
  id, and the fix `chmod -R go-w ~/.fx/sessions/{id}` (`"$FX_HOME"` in
  place of `~/.fx` when that is set), which needs no quoting since an id
  holds only letters, digits, `.`, `-` and `_`. A name too long for the reason
  is left out, not cut. `fx session {id}` and `fx session recover` refuse
  it as unsafe storage (`DurablePathUnsafe`) with that reason; a
  symlinked or FIFO folder too, without one. Conversion, `fx ask
  --resume` and `fx doctor` report it unreadable with that reason, and
  its v1 folder stays. The leftover v1 folder of a session v2 already
  holds is kept, not reported. Files deeper in side folders are not
  checked by mode, so opening a member reads two folders: salvage checks
  a saved result against the digest its handle names (D74), and
  conversion copies them as they are. Only mode bits are read, not access
  control lists, as for all of fx's private state, and a group that holds
  only the owner counts as others. `--resume last` picks the newest of the
  merged listing. `fx session {id}` shows an unconverted v1 session read
  only, without converting it. A converted session is a v2 session and
  behaves as one: nothing special for converted sessions. The slow notice
  shows in the app, on `fx ask`'s stderr, and to ACP clients. `fx
  sessions convert` prints `converted N, busy N, unreadable N` and a line
  per skipped session, and exits 1 when any was skipped. A damaged session's
  error names the file and the reason. Internal, by the same pass: a
  registry child whose v1 folder is gone is recorded as lost (D33);
  taking a v1 lock may create a missing `session.lock`, which is not
  content; a v1 child id opened directly answers SessionNotFound, as v2
  does; the sweep runs under the family's locks, so two processes
  converting one family serialize, and `V1Conversion.tla` models two
  converters. **Why:** these were left open when the converter was designed. **Alternative:** refuse the older formats,
  or keep `fx session` v2 only.
- **D62 Decision (2026-10-07, after converting a clone of a
  real profile: 13,970 families converted, 13 unreadable):** a conversion
  first checks every member keeping nothing, then reads and stages one
  member at a time, so memory holds at most one member (a 15-member
  family had peaked at 3.6 GB); families with children are read twice.
  A side file over v2's per-file limit (one real 16.8 GB command replay)
  is left out, named in the trace and the convert output, and the rest of
  the family converts. That member's v1 folder is then kept rather than
  removed (D60), so the file stays where it was, and the notice and the
  convert output name the folder (2026-10-19). The copy names the first
  32 files it left out and counts them all, in place of its v1
  fingerprint, so a later open, or a reuse of the member after a crash,
  keeps that folder whatever has changed in it since, a reuse names those
  files again, an older fx finds no fingerprint to match and keeps the folder too, and `fx doctor` counts
  such folders, a subagent's among them. `V1Conversion.tla`'s `keeps`
  holds such members, and `NoLossOnDelete` checks that no conversion or
  cleanup removes their folders. The v2 listing must stay fast at the
  size conversion creates (about 14,000 sessions took 1.9 s a page):
  fixed in this change, gated by the manager's benchmark. A usage marker
  move came with this decision and went with fx's usage ledger. **Why:**
  the real run showed each limit. **Alternative:** keep whole families in
  memory, refuse the
  family, or fix the listing later.

Settled for removing v1 (2026-10-16):
- **D63 Decision:** libfx's `createFxTerminal({ sessionStore })` keeps
  saving conversations as the snapshots `js_host_session_store` writes
  through `session_codec`, unchanged, and so do the codec parts that
  `sdk/durable.js` uses. Removing v1 removes v1's store on disk, not this
  format: an app's store holds data fx cannot convert for it. **Why:** no
  app's saved conversations are lost. **Alternative:** move the snapshots
  to v2's log, with a conversion in the SDK.
- **D64 Decision:** `fx session recover` on a v1 session salvages it as
  v1's recover did: it copies the start that v1's validated prefix keeps
  (a schema-3 session's manifest boundary) into a fresh v2 session with
  a new id, and never changes the v1 session, which stays listed and can
  be salvaged again. A healthy v1 session answers that no recovery is
  needed, in an older format too, where v1 asked for `migrate` first;
  damage v1 could not get past is reported as such, a busy one is
  busy, and a subagent child is refused as v1 refused it.
  `V1Conversion.tla` models it (`SBegin`, `SFinish`,
  `SalvageLeavesSource`, `RefusedOnlyWithCause`) with two kinds of damage:
  one v1's recover salvages and one it cannot. **Why:** a user with a
  damaged v1 session keeps the way back v1 gave. **Alternative:** drop
  salvage, which leaves such a session unreadable.
- **D65 Decision (amends D8 and D57):** removing v1 keeps the converter
  and v1's read path, with no release set for their removal: a user may
  open a v1 session after any number of releases. Everything else of v1
  goes in one change: the writer, the switch, the listing and catalog,
  migration and every host branch. The converter's checks run against
  v1 sessions written by a built v1 writer, the last commit with v1 and
  older releases, since the new build writes no v1. **Why:** no user's
  session becomes unreadable. **Alternative:** remove the converter one
  release later, as D57 had it.
- **D66 Decision:** a v1 session today's v1 cannot continue stays as it
  is, read only: a schema-3 prompt that is not UTF-8, which v1 shows but
  cannot continue or salvage (`InvalidConversationEvent`), is refused by
  the converter with the file, the turn and the reason, and `fx session`
  shows it. **Why:** the new build loses nothing v1 had, and adds no
  rewriting of a prompt. **Alternative:** convert it with each invalid
  sequence replaced by U+FFFD.

Settled while removing v1 (2026-10-17):
- **D67 Decision:** the v2 store checks `~/.fx`, `~/.fx/sessions` and
  `v2` when it opens and refuses one that is not a real folder, such as
  a file or a symlink, with `SessionPathUnsafe` before any session is
  asked for: `fx ask` warns and runs without saving, as v1 did, and a
  resume fails with that error. A missing folder is made by the first
  write; one others can read converts (D61). A `--resume <folder>` value
  names the session whose folder sits directly in `v2` under its own
  name: a link in `v2` is no session folder of its own, as the store
  refuses to open one, so it is refused as not a session folder rather
  than read as the session it points to. The path above that last part is
  resolved on the file system, `..` and links included, as `cd -P` would,
  so `<link>/..` is the link's target's parent, not the folder the text
  names. A last part of `..` is resolved with the rest, so
  `<session>/blobs/..` names that session. **Why:** every write would
  fail on such a path, and the user hears why before the turn.
  **Alternative:** fail at the first write, mid-turn.
- **D68 Decision:** the converter's tests read copies of sessions a v1
  release wrote, committed under `tests/fixtures/v1-sessions/` and made
  by its `generate.ts` with v0.0.14, instead of sessions a v1 writer in
  the tree makes. Tests that could only set up through that writer are
  deleted; the cases that still matter on the surviving path are kept as
  fixture tests: a symlinked side folder, a legacy authority fence, zero
  image ids and a FIFO in a session. **Why:** the writer goes with v1,
  and a release's output is what users have on disk. **Alternative:**
  keep the v1 writer for tests only.
- **D69 Decision:** the converter repairs a schema-2 session's prompt
  image ids as v1's resume did (`repair_legacy_zero_image_ids`): images
  saved with id 0 get the numbers v1 gave them, and the prompt's text is
  renumbered to match. **Why:** a converted session shows its images as
  v1 showed them. **Alternative:** keep the zeros, which collide.
- **D70 Decision:** a schema-2 snapshot with a pending `legacy_to_v3`
  authority fence is refused (`InvalidSessionFormat`) and keeps its v1
  folder for `fx session recover`; one whose upgrade already published
  converts despite a leftover fence. **Why:** as in v1, an upgrade left
  half done is not guessed at. **Alternative:** convert past the fence.
- **D71 Decision:** resuming a subagent child's id directly, with `fx
  ask --resume-id`, `fx --resume` or ACP `session/load`, fails with v1's
  message: subagent child sessions cannot be resumed directly; message
  the named agent from its parent session. **Why:** it tells the user
  what to do instead. **Alternative:** a plain not-found.
- **D72 Decision:** `fx session recover` on a v1 session whose
  `permissions.json` is malformed or empty copies its conversation
  without the saved permission rules, says so
  (`permission_rules_dropped`), and leaves the v1 session as it was. A
  resume still refuses to convert it. **Why:** a damaged file of rules
  does not cost the conversation. **Alternative:** refuse, as conversion
  does.
- **D73 Decision:** `fx doctor` counts the v1 sessions not converted yet
  and names each one that cannot be converted, with its reason and what
  `fx session recover` would copy: the conversation without its rules,
  its good turns, or nothing. It reads each with the converter's own
  check, skips a busy one, and shares doctor's limit on sessions
  checked. **Why:** a user sees which old sessions need attention before
  opening them. **Alternative:** report only v2 sessions.
- **D74 Decision:** salvage checks each side file that a kept tool
  result or command replay names, by its size and the digest in its
  handle. A missing or changed file is left out, its result says the
  content is unavailable, and the recovery reports
  `recovered_with_unverified_artifacts` and exits 1. v1 refused the
  whole recovery. **Why:** a damaged side file costs one result, not the
  session. **Alternative:** refuse, as v1 did.
- **D75 Decision:** a v1 log whose context checkpoint splits a tool call
  from its result keeps converting: the model gets the checkpoint's
  summary, then the whole first turn, and `fx session recover` answers
  that no recovery is needed. **Why:** nothing is lost. **Alternative:**
  drop the split turn.
- **D76 Decision:** `--resume last` and `fx session last`, when they
  find nothing to open but skipped an unreadable v1 session, fail with
  `NoReadableSessions` instead of `NoSavedSessions`. **Why:** the user
  learns that a session exists and is damaged. **Alternative:** say
  there are none.
- **D77 Decision:** a converted v1 session whose last turn never ended
  keeps that turn, marked interrupted as failed (D1). v1's next writable
  open discarded it unless a checkpoint covered it. **Why:** no
  truncation. **Alternative:** discard it, as v1 did.
- **D78 Decision:** `fx session --id` on a damaged v1 session fails with
  `InvalidSessionFormat`, the file and the reason the converter's check
  gives, and points at `fx doctor`. **Why:** the user can act on it.
  **Alternative:** a generic message that the session is corrupt.
- **D79 Decision (amends D44; D89 amends it):** each request names the
  saved file of every prompt image it sends, as
  `[Image #N (type) is saved at "<path>".]` ahead of the prompt, and the
  notice for an image too large to send, or left out to keep a request
  within its size limit, names the same file, in the running process and
  after a resume alike. That file is the image's blob (D89). An image
  with no saved file, one the store did not save or one in a session
  that is not saved, is named by no note, and its notices name no file.
  **Why:** the model can read the original to make a smaller copy, or
  open the image it sees with tools, as v1's `images/` folder let it.
  **Alternative:** tell the model no local file is available.
- **D80 Decision:** when fx is killed while a response is being retried,
  the reopened session shows the turn's finished pieces, such as a tool
  call and its result, and the turn as interrupted, but not the text
  streamed by the attempt being retried, which v1 kept. An fx session's
  `_meta.fx.continueRecovery` over ACP continues the turn a crash or a
  closed window stopped, or an upgrade restart yielded, as the same turn,
  as `fx -c` does; a libfx session continues the turn its journal left
  open. **Why:** text from an attempt
  being retried is not a result, and the next turn never sends it.
  **Alternative:** save it in the open turn.
- **D81 Decision:** when fx relaunches itself after an update and the
  session it hands over had no turn, so that nothing of it was saved
  (D2), the new build opens a fresh session with the update's notice
  instead of failing to find it. Only that relaunch does so; a resume of
  a missing id typed by a user still fails with `SessionNotFound`.
  **Why:** v1 saved every session at startup, and an update must not
  leave the user without fx. **Alternative:** exit with a message saying
  there was nothing to resume.
- **D82 Decision:** an image the oldest format (schema 2) saved only as
  the path of its original file is captured from that file once when the
  session converts, with the checks of any new capture, as v1's resume
  did (`repair_legacy_image_snapshots`). One that cannot be captured,
  because its file is gone, unreadable, not a supported image or too
  large, is left out of that prompt with a trace line, and the prompt's
  text stays as it was, as in v1. **Why:** the model sees the images v1
  sent. **Alternative:** convert them without bytes, which the model
  never sees.
- **D83 Decision:** tests of a prompt with many images, one of them
  damaged, run on a committed v1 fixture, `many-images`: one v0.0.14
  session with twenty images. The fixture generator takes
  `FX_FIXTURE_KINDS` to rebuild only the kinds it names. **Why:** a test
  damages what a user can have, a v1 session's own files; damaging a v2
  log tests the checksum on every line (D4) instead. **Alternative:**
  write the damaged session by hand in each test.
- **D84 Decision:** recalling a prompt from the input history uses the
  image bytes saved with the prompt, checked against their digest, so a
  damaged or deleted captured file no longer refuses the recall. The
  recalled image keeps those bytes inline and writes no file, so its turn
  saves it as a blob as it does any prompt image (D89); a copy in the
  temporary folder would be gone once fx exits. The composer tests pin
  that the recall succeeds and names the same blob. **Why:** the saved
  bytes are the prompt's image; the captured file is a temporary copy.
  **Alternative:** read the captured file again, as v1 did.
- **D85 Decision:** `Wiring.tla` models one store. The backend choice
  (`Backends`, `backend`, `wrote`, `OneBackend`) and the usage ledger
  (`usageSplit`, `marker`, `UsageNeverSilent`) leave it, its trace
  module and its mutants, and `profile_paths` loses the unused usage
  names. The `rollout/` models keep their own `OneBackend` as the record
  of the rollout. **Why:** with v1 and the usage ledger gone, those states
  cannot happen. **Alternative:** keep them, checking states fx cannot
  reach.
- **D86 Decision:** `-c`, when the new store remembers no session for the
  workspace and fx cannot read v1's bookmark (not a plain file, the wrong
  mode, unreadable or malformed), exits 1 saying the remembered session ID
  could not be read and naming `fx -r` and `fx --resume <id>`, as v1 did.
  A missing bookmark still means no remembered session. **Why:** the user
  learns what happened and what to do instead of seeing an error name.
  **Alternative:** treat an unreadable bookmark as none.
- **D87 Decision:** a compaction inside a turn keeps that turn from where
  the summary ends. Its `compacted` line saves the steps and steering
  messages of the first kept turn that the summary covers
  (`keep_tool_steps`, `keep_steering`), and a resume leaves them out of
  that turn, as fx's history does once it compacts; a later cut inside
  the same turn counts on from there. fx streams and commits such a turn
  whole, the covered steps too (`TurnFinalizationGuard.savedExecution`),
  so the transcript, Ctrl+O and `session/load` show the turn as it ran;
  an older fx wrote it again from the cut, superseding the first copy,
  and a resume reads that copy as it is. When a write still has to
  supersede such a turn, as after a stream that no longer matches, its
  fresh copy has a new number, so a resume cannot trim it: that copy holds
  fx's view after the cut, and a trace line names the steps the transcript
  loses (`TurnView`, `TurnStream.tla` CopyHoldsView). The converter takes the same counts
  from a v1 checkpoint's coverage, as v1's writer counted them, so a
  converted session shows the model the turn's prompt and the steps after
  the summary, as v1 did. A line without them, or a turn that no longer has
  those steps, keeps the whole turn. **Why:** the steps the summary covers
  reached the model a second time, up to 170 messages in real sessions,
  enough to fill the window on resume. **Alternative:** keep whole turns.
- **D88 Decision:** a v1 subagent whose parent is not a v1 root, such as
  a subagent's own subagent from before v0.0.8 (since then a subagent has
  no subagent tool, so no fx opens one), or one whose parent is gone or
  does not list it, is kept as it is. `fx sessions convert` names each
  under `kept` and `fx doctor` names each too, with the reason, and its
  family converts without it. **Why:** no v1 session is left unexplained.
  **Alternative:** convert descendants at every depth, for sessions no
  build opens.

Settled for prompt images (2026-10-19, after a model searched the disk
for an image pasted into its prompt):
- **D89 Decision (amends D44 and D79):** each prompt image becomes its own
  blob, named by its digest, when its turn starts and before the turn's
  first request is built (`AgentRuntimeDeps.save_prompt_images`). D44's
  reason for keeping prompt images inside the user's item holds when an
  image is captured, before the session is on disk, but not when its turn
  starts.
  - The `user` item names the image by `blob`, without its base64 bytes or
    the temporary snapshot path of the process that captured it. The blob
    is listed on the turn's next item, so a fork hard-links it and
    `verify` checks it.
  - A conversion's import saves each converted prompt image the same way,
    and a recalled image keeps its bytes (D84), so its turn saves it too.
  - In memory a saved image is only its handle too: the blob's path and
    its digest. Whatever needs the bytes, a request, Vision or a recall,
    reads them from the blob and checks them against the digest, as v1
    read an image's snapshot file. A resumed session loads no image bytes,
    and the turn's own copy drops them once the blob is saved. The
    request still sends the bytes inline. Its note and every notice for an
    image left out of it name the blob's path (D79), so the model can open
    the image with its tools.
  - Every save lists the blob again, so the next turn that sends an image
    repairs a listing a crash lost. The session remembers the digests it
    saved, so every copy of the turn a host commits encodes the same way
    and the commit matches what was streamed.
  - An image the store does not save keeps its bytes inline, as before,
    and no note or notice names a file for it. A blob an item names that
    is gone damages the session when it opens (D39). One whose bytes were
    damaged is found by `verify` and by any reader, which leaves the image
    out as it does a damaged snapshot. Items written before D89 read as
    they did.
  - `PromptImages.tla` checks that a note names only a saved, listed blob,
    that every request sends every image, and that a fork holds every blob
    its items name, for a conversion's import as for a turn. `mutants.py`
    plants eight bugs against it.

  **Why:** D79 kept each image twice, as its blob and as base64 inside the
  item, a third larger than its bytes, and wrote both only when the user
  item was written, after the first request named the blob. Keeping the
  bytes in memory too would hold every image of a long session for as long
  as it is open, and copy them again for each turn's Vision catalog.
  **Alternative:** save at capture, when no session is on disk (D44);
  keep D79's two copies; load every blob when the session opens; or name
  the temporary snapshot, which is gone when its process exits.

Settled for `/status` (2026-10-23, after a user could find a session's id
only by quitting):
- **D90 Decision (amends D2's exit line and D58):** `/status` in the
  interactive app opens a panel in the footer, and writes nothing to the
  transcript. Its first line names the open session as `<id> · saved`
  exactly when its log is on disk, so `fx --resume <id>` opens it, and as
  `<id> · not saved yet` before then. A shell with no session, because none
  could be created, shows `none · this shell can't save sessions`. While
  the panel is open, it follows a turn that saves the session or ends. The
  manager answers whether the log is on disk
  (`Session.onDisk`): from the publish of the first turn, or from the open
  of a resumed or forked session. A failed session keeps the log it had.
  One whose first publish failed counts as not on disk, though the publish
  may have landed before the failure, so `/status` errs toward unsaved.
  - The adapter's `saved` asks the manager instead of counting turns. A
    fork before the first prompt holds no turn, but its log is on disk
    from the fork, and resume opens it. Counting turns hid it: the exit
    line left it out, while `/status` would have to show it as unsaved.
    Now the exit line and `/status` give the same answer for every
    session.
  - `fx status` runs outside any session and shows none.
  - `tests/tla/session/ShellSession.tla` models the open session across
    launches, prompts, `/new`, `/clear`, `/resume`, `/fork`, quitting and
    crashes, with what `/status` and the exit line say. Its planted bugs
    include counting turns. `tests/tla/drivers/session/` runs the real
    binary along it and has TLC check every run.

  **Why:** a user who wants to come back to a session needs its id while
  it is open, and an id is useful only when fx says truthfully whether it
  can be resumed yet. **Alternative:** show the id only once saved; print
  the full `fx --resume` command; or keep counting turns and show a fork
  before its first prompt as unsaved, though resume opens it.
- **D91 Decision (amends D44):** a command's output handle is
  `fx-command-replay-`, a random 12-hex id for the run, `-`, the body's
  full hash and `.bin`. Readers take the hash after the handle's last `-`,
  as they do for every v2 handle, so no name index exists, a handle from
  before this decision still resolves, and two runs with the same output
  keep sharing one blob. **Why:** a handle that was only the output's hash
  gave two commands with identical output the same handle, so the model
  read a later result as a replay of an earlier one. **Alternative:** hash
  the command into the body, which changes the replay format and still
  repeats a handle when the same command prints the same output twice.
- **D92 Decision (amends D25):** after each main-model reply, fx adds the
  reply's provider token counts to the session's totals and writes them as
  `set usage`: `input_tokens`, `output_tokens`, `cache_read_tokens`,
  `cache_write_tokens` and `reasoning_tokens`, each null until a provider
  reports it. The first reply a process records reads the totals from the
  newest `set usage`, so a resumed or forked session keeps counting; a value
  in any other shape counts from zero. Each session's totals cover its own
  replies: a subagent child writes its totals in its own log, and its
  parent's leave them out, as `fx ask --json` does. **Why:** a run that is
  killed or times out never
  reaches the end of its turn, and its log is the only record a benchmark
  harness can read afterwards. **Alternative:** put each reply's counts on
  its `assistant` item, which a reply with no text and no provider replay
  does not write.
- **D121 Decision (amends D92):** while `experimental.provider_usage` is on,
  the same `set usage` value also keeps who billed each request, after the
  D92 totals: `providers`, as `{"v":1,"rows":[...],"open":[...]}`
  (`src/core/session_usage/session_usage.zig`). A row is one provider label
  and billing mode (`metered`, `subscription`, or null when fx cannot tell)
  with the settled sum of its requests: their count, their five token
  counts, null while no request reported one, their known amounts in `usd`
  and `credits` as decimal strings, never added to each other, and how many
  requests had each price status (`reported`, `estimated`, `partial`,
  `pending`, `unavailable`). An open entry is one request the provider
  named, by provider and id, with its own counts and price; a row's total
  is its settled sum plus its open entries.
  - **Once per request:** a reply whose provider and id match an open
    entry is the same request again, such as a repeated confirmation: its
    newest evidence replaces the entry's, so a confirmed price replaces a
    pending one and newer counts replace older ones, while a count the
    reply leaves out keeps the one the entry knows. The D92 totals do not
    count it again: they move by the same change to its counts, so they
    count it once at its newest counts. A request keeps
    the row it was first counted in. A reply with no id, and the oldest open
    entry once 16 are open, settle into their row for good; the same id
    after that counts as a new request. A retry the provider charged again
    has its own id and counts on its own.
  - **Stop and resume:** the request and the totals land in the one line
    D92 writes after each reply, so a stop or a kill at any point keeps
    every request saved before it. A resume or a fork reads the newest
    value; nothing replays a saved request into it, so a replay adds
    nothing, and each request the resumed turn sends again counts.
  - **Gateway prices:** an AI Gateway request's price is the debit its
    finish frame confirms, `gatewayCost`, surcharges included
    (`src/gateway/gateway_charge.zig`); without one it is pending while its
    generation id can still confirm one, and unavailable otherwise. A
    request that a stop ends after its finish keeps a confirmed price
    (`tests/tla/gateway_charge/GatewayCharge.tla` StopKeepsConfirmed).
  - **Older sessions:** a value with no `providers` keeps its totals
    unattributed: the first request this fx records starts an empty record,
    and the totals go on counting past it. A record of another version, or
    one that breaks these rules, is a newer fx's or a damaged one: fx keeps
    its bytes as it read them, at any depth, and counts only the totals
    (RULES H2). A release from
    before D121 reads the totals and passes over `providers`, and its next
    write drops the record, which leaves the rest unattributed again.
  - **Limits:** at most 44 rows: each built-in provider in every billing
    mode, and each of the 32 custom connections, whose billing fx cannot
    tell. Usage of a pair past that counts only in the totals. Provider labels and ids follow the call
    record's text rule (`types.validModelCallText`); an id that breaks it
    counts as none. While the experiment is off, fx writes the D92 value
    alone, as before.

  **Why:** one account pays for many sessions and one session uses several
  providers, so a session's charges come from its own requests, never from
  an account's balance. Keeping them in the value D92 already writes adds
  no line, no set key, and no item kind that a released fx would refuse.
  **Alternative:** a `set` key of its own, which the released session
  manager refuses as a bad line; or each request on its `model_call` item,
  which a turn saves only at a step boundary, so a kill loses it, and which
  a reader must fold over the whole log.

Settled for context notes (2026-10-22, to add context mid-session without
rewriting a cached prompt prefix):
- **D93 Decision:** a context note is text fx adds to a turn after its
  latest message, such as the scoped rules a tool call reaches, a changed
  git branch, or a skill's note. Each note is its own
  `context_note` item, whose `data` is the note's text, like `steering`,
  and the instruction files it delivered, each with a stamp of the file's
  size, modification time and inode.
  - **Position:** a note sits at a step boundary, right after the user's
    message or after the last result of a step, never inside a step's
    results. At one boundary the turn's notes come before its steering, so
    fx adds a note there only before it places that boundary's steering.
    The item is written at that boundary, and a resume rebuilds the note
    there as a flagged system message, so a resumed turn sends the messages
    the live turn sent.
  - **Carrier:** no provider gets a note as a message of its own. Each
    request appends a note to the end of the last tool result of its step,
    past that step's permission feedback, the same way for a live and a
    resumed turn (`src/core/agent/stream_provider.zig` carryContextNotes);
    the saved order does not change. The session-start instructions always
    say what such a block is and that the user's instructions come first
    (`src/builtins/context.zig` project_instruction_guidance), so they do
    not change when rules arrive. The same request escapes every
    `<scoped-rules` and `</scoped-rules` in tool output, in any case, to
    `&lt;`, so a tool's own output cannot open the block; the user's text
    and the note are left as they are. A note with no tool result before it
    joins the user message right before it, such as the turn's own message
    for a note at its start; after any other message, which only a
    compaction that keeps a note but not its step leaves, it is sent as a
    user message of its own. With a system message instead,
    providers each broke the cache differently: Claude when a user message
    followed the note, Kimi when the note was last, and Qwen rejected it
    (`tests/tla/prompt_context/PromptCache.tla` Carrier, p6-note-claude.cfg
    and p6-note-openai.cfg).
  - **Delivered rules:** a turn counts each file a saved note delivered as
    delivered while its stamp still matches, so a tool call that reaches it
    again does not deliver it again. fx no longer rebuilds rules from earlier
    tool calls into the instructions.
  - **Changed rules** (revised 2026-12-13): the instructions keep the
    project rules the conversation first sent, or after a resume the rules
    it saved (Saved rules), so an edited rule file never rewrites the
    cached prefix. Each turn starts by checking
    every rule file the model holds a copy of: the session-start files, a
    session-start file that appeared since, and each file a saved note
    delivered (`src/core/agent/runtime/orchestrator.zig` queueRuleUpdates).
    A changed file goes in a note on the turn's own message: its changed
    lines when they are shorter than half the file, or else the whole file,
    which says it replaces the earlier copy
    (`src/core/rule_updates/rule_updates.zig`). A deleted file gets a note
    that its rules no longer apply. The note saves each file with its
    stamp, so the gate does not deliver the file again. fx checks a
    folder's path and the outside-read policy before it stats a file, so
    nothing about a file it may not read reaches the model. The policy
    judges the file by its own path, also when the file is gone, so a rule
    that names only that file
    keeps its deletion quiet too, and the files that saved notes name get
    the same checks when a turn reads them back. A file it cannot stat keeps
    its copy, and only a missing or empty file counts as deleted; a file
    under a path part that is no longer a folder is missing too, and the
    policy judges it by its path with every symlink on the way resolved,
    also a symlink to a file, so a link cannot hide a refused folder. The
    newest saved note on a file decides what a resumed turn counts: a note
    that said the file is gone ends the delivery an older note gave, and the
    reminder that its rules still apply, even when fx cannot stat the file
    now. The notes of the interrupted turn being recovered count as the
    turn's own, so a file one of them delivered gets no reminder either. A
    file the total limit left out of the
    instructions or of a later selection holds no copy, does not count as
    delivered, and gets no notice that it was cut, and updates that do not
    fit in `project_instructions_total_bytes` wait for a later turn.
  - **Saved rules** (revised 2026-12-15): the turn that gathers the
    instructions' project rules saves them once, in every save from its
    first, as a `sent_rules` item: the project-rules text, the workspace,
    the conversation's compaction count, and each file's copy, its stamp
    and, for a host file, its text. The item comes after any toolbox item
    (D103) and before `runtime_context` (D94). A resume, `/resume`, or an
    ACP `session/load` in the same workspace sends those instructions again
    and takes each file that a later saved note names at the note's stamp,
    without its text. Its first turn then checks the files as every turn
    does, so an edit made while fx was closed rides on that turn's message
    and the provider's cached prefix stays
    (`tests/tla/prompt_context/PromptCache.tla` closed_edit, invariants
    MidSessionKeepsHistory and EditReachesModel, p6-current-closed-edit.cfg
    and p6-mutant-closed-edit-not-noted.cfg). A file whose copy holds only
    a stamp goes whole. A recovered turn takes the rules its first attempt
    saved. A compaction gathers the instructions again, and so does a
    resume when the newest saved rules came before the newest compaction or
    from another workspace, as when the session's folder moved (D112); a
    file that a saved note covers and that changed since then goes whole,
    so no older note contradicts the instructions (`PromptCache.tla`
    "edit", p6-mutant-edit-in-instructions.cfg).
  - **Older fx:** an fx from before D93 does not know the type and leaves
    the item out (D17), so it reads the turn without the note. An fx from
    before the saved rules leaves the `sent_rules` item out the same way
    and gathers the instructions again on a resume, as before.
  - **libfx and ACP saved state:** the execution JSON in
    `session_codec.zig` names notes only in schema version 11, written only
    for a turn that has notes; a turn without them keeps version 10 and its
    bytes. An older fx rejects version 11, as it rejects every newer
    version. A libfx journal event, kernel checkpoint, or snapshot that
    holds such a turn is written as version 4, so an older libfx reports a
    newer journal format, `FxJournalVersionError`, instead of an invalid
    journal; one without notes keeps its earlier version. Saved rules need
    schema version 15, written only for the turn that saved them, which
    names every key version 14 names and adds `sent_rules`; libfx versions
    the journal, checkpoint, and snapshot that hold it the same way.
  - **Compaction:** notes in turns a summary covers go with them. In the
    first kept turn, the notes before the cut's step boundary go, and so do
    the notes at that boundary when the cut also covers steering there,
    which follows them; the rest count from the cut, as steering does
    (D87). The `compacted` line keeps only `keep_tool_steps` and
    `keep_steering`: the notes the cut covers follow from those. The
    summarizer reads no notes.
  - **Who gets them:** every model and provider, libfx hosts included,
    since a tool result is part of every provider's conversation. ACP
    clients never see them replayed.

  **Why:** text that changes during a session, added to the instructions,
  rewrites the cached prefix of every request after it. A note on the
  newest tool result leaves that prefix as it was, and saving it where it
  was sent keeps the next request, and a resumed one, the same as the last.
  Live replays of ten model families followed the rules as well as with
  the rules in the instructions, and read the whole conversation from the
  cache.
  **Alternative:** a system message after the latest message, which needs
  a list of the models it works for; a user message of its own, which the
  model reads as the user's words; or keep notes only in memory, so a
  resume sends a different request and loses the cache.

Settled for the runtime context (2026-10-24, so a changed branch, date or
permission mode does not rewrite a cached prompt prefix):
- **D94 Decision:** a session sends one runtime context ahead of the
  history on every request: the system messages a host adds after the
  stable instructions, such as the `<fx-turn-context>` block with its date
  and git branch, the permission mode and the other runtime notes. The
  turn that captures it saves it with that turn, and later turns, resumed
  ones included, send that saved copy unchanged.
  - **Capture:** the first step of a turn captures the host's runtime
    context when no retained turn saved one, which is the session's first
    turn and the first turn after a compaction summary. The turn's
    `runtime_context` item comes right after its user message, and every
    save of the turn carries it, so a streamed turn keeps the same prefix.
    In the execution JSON it needs schema version 12, written only for that
    turn, and libfx versions the journal, checkpoint, and snapshot that hold
    it as D93 does.
  - **Changes:** before each request fx compares the host's current runtime
    context with what the model last saw: the newest update note in the
    retained turns, or else the saved copy. When they differ, an update
    note with the whole current runtime context, opened by
    `<fx-context-update>`, becomes a context note (D93) at that step
    boundary, before its steering. It rides on the turn's user message when
    the change happened between turns, and on the tool result of the step
    that made it otherwise. Tool output escapes the tag the way it escapes
    `<scoped-rules` (`src/core/agent/stream_provider.zig` carryContextNotes).
    The system prompt says what the block is and that its values replace
    the runtime context from then on (`src/builtins/system_prompt.md`);
    without that line, GPT-6.1 kept the instructions' permission mode.
    When only the trailing subagent roster message changed, the
    `<fx-context-update>` uses a roster-only preface stating that all other
    runtime context values remain unchanged, carrying only the roster header
    and bullet rows (or `"Runtime context: your subagents. None are open."`)
    without the trailing static guidance; any non-roster change still emits
    the full-replacement update, and state restoration tracks both the newest
    full update and any newer compact roster update.
  - **Compaction:** fx's own summary starts a new prefix, so the first
    request after it captures the current runtime context, including the
    rest of the turn that wrote it. A turn that sent an earlier turn's copy
    captures it there and saves it in the summary record, the checkpoint's
    `runtime_context` (`src/core/compactor/checkpoint.zig`), not on the
    turn, so nothing the turn already saved is written again (D87). The
    summary record is one write, with its copy in it. Later turns and
    resumes read the copy from the summary and send the same bytes after it
    (`src/core/agent/runtime/runtime_context.zig` restartAfterSummary,
    `tests/tla/prompt_context/PromptCache.tla` "summary"). A turn that
    captured its own copy keeps it, and so does a turn the summary kept:
    the requests after the summary then send the kept turn's copy, not the
    summary's. A summary that saved no copy, such as a manual `/compact`
    between turns or one an older fx wrote, ends the search, so the next
    turn captures one; nothing was sent after it before then. An update the
    cut removed no longer counts. An update kept after the summary, in a
    kept turn or in the running turn's kept messages, still counts as what
    the model last saw, so a turn whose new copy differs from it adds one
    more update, and only one. A provider's compaction block keeps the copy
    the turns after it were sent with.
  - **Older fx:** an fx from before D94 leaves the item out (D17) and
    rebuilds the runtime context for every request, as it did.

  **Why:** the runtime context sits ahead of the history, so any change to
  it, a date rollover, a branch switch or a new permission mode, made the
  next request read the whole conversation uncached. A saved copy keeps
  those bytes the same for the session and its resumes, and the update
  costs only its own tokens (`tests/tla/prompt_context/PromptCache.tla`
  "outside", p6-mutant-overlay-rebuilt.cfg and
  p6-mutant-overlay-not-saved.cfg).
  **Alternative:** keep the runtime context only in memory, which a resume
  or `fx ask --resume` rebuilds with new values; list only the changed
  fields, which needs a parser for each runtime note; or move the runtime
  context onto the first user message, which changes every session's
  prompt for every model.

Settled for named skills (2026-10-24, so naming a skill does not rewrite a
cached prompt prefix; revised 2026-11-09, so later turns send the skill turn
as it was sent):
- **D95 Decision:** the text of a skill the user names with `$name` rides
  on that turn's user message, and the turn saves it as sent.
  - **The turn:** fx loads the full text as before and adds it as a
    context note (D93) at the turn's first step boundary, after any note
    already there, so it joins the user's message. Every request of the
    turn sends it there, and the instructions stay as they were.
  - **Saved:** the turn saves the note with the full text, so later turns
    and resumes send that turn's message exactly as the turn sent it. A
    recovered turn keeps the note its checkpoint saved. A session an older
    fx saved holds a short note opened by `<fx-skill-used>` in the text's
    place; later turns send it as saved, and a turn recovered from such a
    checkpoint sends the full text there again.
  - **Compaction:** when an in-turn compaction cuts the note, fx adds it
    again where the kept messages start, so the text still rides on the
    turn's message.

  **Why:** the text sat in the instructions for one turn, so it rewrote the
  cached prefix twice: when it appeared and when it went. On the message,
  the skill turn reads the whole conversation from the cache. In live runs
  of eleven model families, every skill turn followed the skill, against ten
  of eleven with the text in the instructions. Until the revision the turn
  saved a short note in the text's place, so the next turn paid again from
  that message. Anthropic models from 5.1 on bind each thinking block to
  everything sent before it and reject or drop the block when that changes,
  so the swap broke the skill turn's thinking on the next request: Fable 5.2
  dropped it at the turn's first step. Keeping the text costs its tokens on
  every later request, read from the cache, and keeps the whole conversation
  cached for every family.
  **Alternative:** swap the text for a short note on later turns, which
  breaks that thinking check, or keep it in the instructions.
- **D96 Decision:** every model call a turn's agent loop makes, its
  retries, replays after a refreshed login, failed attempts and compactions
  included, is saved with the turn as a `model_call`
  item: when it settled, how long it took, what it was for, how it ended,
  the provider, model and serving provider, the gateway's generation id or
  the provider's response id, the finish or failure kind, a retry wait, and
  the tokens. Ctrl+O shows each where it happened, live and after a resume.
  The model never sees one.
  - **Place:** a record keeps the tool step boundary of the call
    (`after_tool_step_count`) and how many of the turn's steering messages
    came before it (`after_steering_count`), both taken from the first save
    after the call settles and kept from then on. A write puts a boundary's
    records after its notes, before each steering message they don't
    count, and before the step's pieces, so every write of a turn only adds
    to the end and a streamed turn keeps its prefix, also when a message
    such as a subagent's report arrives after a saved call
    (`tests/tla/full_detail/FullDetailLog.tla` AppendOnly). A replay shows
    a step's failed attempts before its text and the call that wrote it
    after (`FullDetailOrder.tla` ReplayMatchesSaved).
  - **Compaction:** an in-turn cut, and a resume's view after one, leaves
    out the records of the steps it covers and counts the rest from the
    cut, as it does steering (`history_range.rebasedModelCalls`).
  - **Reading:** a record is read with its unknown fields ignored, and one
    whose strings aren't short, valid UTF-8 without control characters, or
    whose numbers are out of range, is left out with a trace line, so a
    record never fails a session. A v1 log never holds one.
  - **Older fx:** an fx from before D96 leaves the item out (D17).
  - **Not yet:** calls made inside tools, such as web search and image
    descriptions, and the permission reviewer's calls have no record.

  **Why:** the generation id is what support and billing ask for, and a call
  record kept only in memory was gone after a restart, so Ctrl+O showed
  ids only for the session's newest live calls, all at the top of its first
  page. Saving them with the turn costs one short line per call.
  **Alternative:** keep records in memory only, or in a separate file,
  which a resume and a fork would have to join back to their turns.
- **D97 Decision:** a session switch keeps the session's subagents, and
  `/fork` can take a copy of each of them.
  - **Switch:** `/fork`, `/resume`, `/new`, `/clear` and `/reset` stop the
    session's subagents before its close joins their slot threads, as
    `/close` and quit do (`stopSubagentsForSwitch`). Only the work they
    have running ends, as cancelled and owing no report. None is closed
    for good, so the session's log still lists them: reopened, it shows
    them, and each takes new work with its history. A line in the session
    the switch opens says how many tasks it stopped. Before, the close
    joined a hosted child's slot thread while that thread waited for the
    main loop to end its run, and the app froze. `Wiring.tla` gains the
    one-threaded main loop: a close is `StartClose`, then `Close`, and
    starts only once the children are joined (`StoppedFirst`), so a
    started close always ends (`SwitchEnds`, under `LiveSpec`). The trace
    check takes each `Close` line as both steps.
  - **Fork:** when the session had subagents at the chosen prompt, the
    menu asks once, `Bring N subagents into the fork?`: Enter or `y`
    forks with a copy of each, `n` or Esc without. A subagent made after
    that prompt is not offered, nor one closed for good, nor one whose
    newest work there was lost, which had no log to copy (D33). Each copy is a
    new child session of the fork whose lines are the child's own up to
    the fork point, byte for byte, and the fork's first batch registers
    each copy as one finished work item with the child's spawn data
    (`openForkWithChildren`; `stateAt` reads the children as they stood at
    the fork point). A child's turn can hold many work items, so its cut
    is the time of the fork point's line, not a turn: a turn open there
    ends in the copy as cancelled, as Esc ends one, and so does the copy's
    registration. A copy's finish says it owes no report, so not even an
    interrupted work wakes the fork. Every copy is on disk before the
    fork, so the fork never names a copy that is missing and has all of
    them or none. A failure before the fork is published deletes the
    copies it made; a crash between
    the copies and the fork can leave a copy no session names, which
    nothing lists. That copy is not a spawned child of any session, so it
    is outside `Subagents.tla`'s `NoOrphanChild`; writing the fork first
    would instead leave the fork naming a copy that is missing. The source
    and its children are never written. A child's own subagents are not
    copied. A fork's copies are registered after the lines it copied, so
    when a fork is itself forked at a point inside those lines, such as
    before its first own prompt, `stateAt` gives it each copy whose source
    child those lines show at that point, standing as that child stood
    there. It traces a copy of a copy back through each `forked_from`, and
    leaves out a copy whose trail is gone.
  - **Why:** the switch fix sits in the one step all five commands share
    and reuses `/close`'s stop. The copy is made by the manager, as a fork
    is, so it adds no format beyond `forked_from` on a child, and stays
    checkable byte for byte.
  - **Alternative:** refuse to switch while a subagent works, which can
    block a switch for hours; keep subagents running across the switch,
    which needs a background lifecycle; let the fork own the source's
    children, which two sessions would then write.
  - **Models:** `ForkChildren.tla` models the question, the copies and the
    registration (`OnlyEligible`, `CopyAtPoint`, `RegisteredExist`,
    `AllOrNone`); a line written in the fork point's own millisecond after
    the copy may fall on either side. `trace/ForkLog.tla` accepts a
    child's copy that ends inside a turn only when its next line ends the
    turn as cancelled, and checks its lines against the fork point's time.
- **D98 Decision:** a turn's workspace captures are `workspace_capture`
  items: one per repository and phase, each fx's own JSON object of at most
  256 KiB, kept inline and outside the turn's streamed pieces, as `recovery`
  is. The adapter checks only that the payload is one JSON object without
  surrounding space or line breaks, and stores its bytes as they are
  (`Session.saveWorkspaceCapture`). It reads no field of it: the caller
  keeps the phase the payload names in step with the place it saves it
  at, start or end.
  - **Turn:** a host begins each turn's captures (`beginCaptureTurn`)
    when the turn starts, saves each capture of that turn with the token it
    returns, and commits the turn with `commitTurnWithCaptures` and that
    token. The token closes when that commit lands, or at the next
    `beginCaptureTurn`, which also drops what the old token still holds
    unless that turn ended and waits for its commit (**Ended turn**), so
    a turn that never committed with its token, such as one whose
    `prepareTurn` failed or whose failed commit was never retried, leaves
    nothing for the next: an ended one stays held only for its own token,
    until another ended turn replaces it. A capture that arrives with a closed token is
    refused and dropped with a trace line instead of joining a later turn.
    Tokens come from one counter for the whole process, so no other
    Session, nor the object a resume opens, takes them.
  - **Owner:** the turn open on disk belongs to the token current when the
    write that opened it ran: a streamed piece, `beginTurn` or a prompt
    image. A turn opened for an earlier turn, by `prepareTurn`, a plain
    `commitTurn`, or an import, belongs to no token, and `beginCaptureTurn`
    adopts such a turn when it is still live, since an ACP prompt and a
    prompt image open the turn before its token begins; a kept ended turn
    takes it instead (**Ended turn**). Only the owning token's captures
    enter the open turn, and a commit never continues a turn another token
    owns (**Ended turn**), so ACP's commit of the previous prompt's
    interrupted turn, which runs once the next prompt has begun, never
    takes the next turn's captures.
  - **Start:** written in the open turn at once when the turn is the
    token's. Otherwise it waits in memory for the line that starts the
    token's turn, or for `commitTurnWithCaptures`, which writes it in the
    closing batch. A crash or a close before then loses it, and nothing
    stands in for it. A start written in the open turn, like every streamed
    piece, survives the death of the fx process, but an OS crash or a power
    cut before the next sync, which comes with the turn's end, can lose it
    (D3, D10).
  - **End:** held until `commitTurnWithCaptures`, which writes it in the
    closing batch after the turn's pieces and before `turn_committed` or
    `turn_interrupted`, and the batch's sync covers it and every start
    before it, with what a sync guarantees (D3). A plain `commitTurn`
    writes no capture. A crash before the close leaves the start without
    an end, and a reopen ends the turn `crash` as for any open turn, with
    no end capture made up.
  - **Failed commit:** the captures stay with their token, so a retry of
    the same turn with the same token, as the TUI's pacer makes, writes
    each once and supersedes nothing. When the host instead begins the next
    turn, `beginCaptureTurn` drops them with a trace line naming how many
    were held and how many were already in the turn. A start already
    written stays in the turn the failure left open, and the adapter marks
    that turn as failed even when it streamed nothing, as a subagent
    child's or an ACP prompt's turn may. The next write for the session,
    whether a streamed piece, an opened turn, a stored body or a commit,
    closes it as superseded first and starts a fresh turn, and a start
    saved meanwhile waits for that fresh turn. Until then the failed turn
    is not the active one: `saveRecovery` leaves the record to the fresh
    turn's first write, a compaction never keeps from it, and `close`
    closes it as superseded, so readers drop it with its captures.
  - **Ended turn:** `beginCaptureTurnKeeping` begins the next token as
    `beginCaptureTurn` does, except that when the token it is given is the
    current one, whose turn's end capture is taken but whose commit has
    not landed, it keeps that ended turn's captures for the turn's late
    `commitTurnWithCaptures`, beside the new token's. Saves for the ended
    token are still accepted. Each capture carries its token, a commit
    takes only its own token's captures, and the write that opens a turn
    takes only its opener's held starts. At most one ended turn waits:
    keeping another drops the older one's captures with the
    `superseded_token` trace, and that turn's commit, which still carries
    its own token, writes none of them and never another token's. A turn
    open on disk with no token when an ended turn is kept belongs to the
    ended turn, whose `prepareTurn` opened it just before the late commit,
    so the new token's starts wait for the new turn's own write. A commit
    never continues a turn another token opened, even when nothing
    streamed into it lets the commit compare pieces: a commit with a token
    supersedes a turn any other token opened, and a plain commit, which
    may be the open turn's own, supersedes one that holds its token's
    written starts, as when ACP commits an earlier turn after the next one
    opened with its start. The supersede marks those starts unwritten, so
    that token's own turn writes them again.
  - **Order:** captures keep the order they were saved in. A turn
    superseded for its own reasons writes its start captures again in the
    fresh turn, since readers drop the stale one whole.
  - **Reading:** the replay that rebuilds fx's history skips them, so the
    model's messages, the transcript and a compacted history never show
    one. A resume keeps them where they are, and a fork copies those of the
    turns it holds. A reader of captures applies the replay's rule for
    superseded turns: a turn with a `superseded` item, ended by
    `turn_interrupted`, counts for nothing. In every other turn it takes
    the newest capture for each repository and phase.
  - **Older fx:** an fx from before D98 leaves the item out (D17).
  - **Callers:** `fx ask`, every app instance and ACP capture the
    repository holding the session's folder at each turn's start and end
    while the profile setting `experimental.workspace_capture` is on
    (`src/core/workspace/turn_capture.zig`). A subagent captures its own
    turns into its own session, so captures of work it does after its
    parent's turn are still its turns': through its own agent in the app,
    through `execution.TurnContext` in `fx ask` and ACP. The libfx
    WebAssembly builds do not capture. Before an admitted tool acts in
    another repository, the turn takes that repository's start capture,
    with the tool in `trigger_tool`, and its end capture closes the turn
    with the others.
  - **Host order:** the runtime begins the turn's token, then saves the
    user's prompt through `append_turn_piece`, then starts the start
    capture as its own `std.Io` task, beside the turn's first request, and waits
    for it to be saved before any tool acts (`AgentRuntimeDeps.executeToolCall`
    sends `.settle`), before a reached repository's start, before the end
    capture, before the turn returns however it ends, failed or paused
    included, and before the next turn begins or the host closes the
    session. The prompt's write opens the
    turn for the token, so the start capture is written in it as soon as it
    is taken, possibly after the first streamed pieces, and a process killed
    during the capture, which can take seconds, keeps the prompt. A cancel
    that stops the turn, quitting included, ends a start capture still
    running as it ends any other. The end capture runs on the turn's own thread before the
    commit. In the app that is the agent's worker, as the turn finishes and
    before its finished prompt reaches the UI, so the UI's commit, which
    may run late in the pacer, only writes what is held. The end capture
    returns the turn's token and the worker puts it on the finished prompt
    (`FinishedPrompt.capture_turn`), so the UI commits each turn with its
    own token and never asks `TurnCapture` for one; a turn the UI commits
    that carries no token, such as a local command's, takes no captures.
    `fx ask`, ACP and a subagent commit on the turn's own thread right
    after its end capture, with the current turn's token. A host commits
    with the token only once the turn's end capture is taken.
  - **Prompt after the end:** in the app, a prompt sent while the
    previous answer is still drawn reaches the runtime after the worker
    took that turn's end capture and before the UI committed it, as a
    steering message or as an ordinary prompt, by timing. Either begins a
    new token, takes its own start capture and later its end, as a fresh
    turn does; a steering message inside a turn still running adds
    nothing. The UI's late commit of the ended turn
    uses the token its finished prompt carries, never the new one. The new token begins
    with `beginCaptureTurnKeeping` and the ended token, so the adapter keeps
    the ended turn's captures for that commit beside the new turn's: each
    capture carries its token, a commit takes only its own token's
    captures, and the write that opens a turn takes only its opener's held
    starts. A supersede on either side, as when the new turn's stream
    replaces the ended turn's open turn and the late commit replaces the
    new one's, marks every capture unwritten, and each turn writes its
    starts again in the turn it commits in. At most one ended turn waits:
    when a second turn ends and the next prompt begins a third token
    before the UI commits the first, the adapter keeps the second and
    drops the first's captures with the `superseded_token` trace. The
    first turn's commit then writes no captures, the second's and third's
    each write their own, and no commit ever writes another turn's. A
    turn that never took its end capture, abandoned when a fresh prompt
    begins, is never kept, and its captures drop as before. `fx ask`, ACP
    and a subagent commit each turn before the next begins, so nothing is
    left ended for the next prompt to keep there.
  - **Reached repositories:** a turn captures at most 8 repositories
    besides the session's own. Parallel tool calls that reach different
    repositories capture at the same time; a call that reaches one whose
    start capture is still running waits until it is saved. A repository
    whose worktree root is `/`, the home folder (`$HOME` or the session
    store's home), or an ancestor of it is never captured, so a home
    folder kept as a dotfiles repository stays out of fx's store; the
    trace records the skip. The same rule covers the session's own
    repository: a session whose folder lies in such a repository records
    its start and end as `unavailable` with reason `private_root` and takes
    no tree. A captured tree never holds fx's own folder, `~/.fx` or
    `$FX_HOME`, when the work tree holds it: its files are left out as
    `sensitive`. The worktree root is found as the footer's
    branch is (`src/core/workspace/repo_root.zig`): a `.git` that is a
    symlink or not a directory or gitdir file means no repository.
  - **Fork:** while captures are on, a fork gives the fork's id, and each
    copied subagent's copy, the source's capture refs
    (`capture_store.copySessionRefs`), so retention keeps the captures the
    fork's log names after the source's are evicted. The app copies them
    in a `std.Io` task, so the fork never waits on git; its owner finishes
    the task at teardown. The copy starts only once the fork is committed,
    after the app prepares to switch to it.
  - **First capture:** each capture stops at 2 s, but the first capture of
    a worktree whose store or capture index is new runs until 10 s after
    its setup begins (`first_capture_budget_ms`): it creates them and
    writes every object the new store lacks, which a large repository
    cannot do in 2 s. That turn may wait up to 10 s once per worktree;
    later captures keep 2 s.
  - **Space budget:** a capture never waits for retention's maintenance.
    Its 2 s also bound the check of the space the captures folder takes
    (`capture_retention.check`), which reads `captures/usage` and walks
    only the stores that changed. Over the 5 GiB budget with maintenance
    due, the check starts maintenance as a background `std.Io` task, one
    per process (`turn_capture.Maintenance`), and the capture is recorded
    `unavailable` with reason `budget` at once; a check that runs out of
    time hands the measure to the same task and records `timeout`. Every
    capture is refused as `budget` while that task runs, without measuring,
    and captures are admitted again once it brings the space under the
    target. The task holds `captures/maintenance.lock`, opens its own
    session store, and has 30 s. `fx ask`, the app and the ACP server end
    it as the process ends: it gets 3 s to finish, then is cancelled, stops
    at its next step, and records no maintenance time, so the next capture
    can start it again. A cancel that lands while maintenance reads a
    folder or a file is handed back to the task (`std.Io.recancel`), so its
    next git run stops too and the process ends within those 3 s. Each prune takes only
    unreachable objects older than the moment maintenance took the store's
    every capture lock, so a prune still running after fx dies cannot
    delete an object a new capture wrote.
  - **Cancel:** a cancel that stops the turn (Ctrl+C in the app or
    `fx ask`, an approval's cancel, ACP `session/cancel` or the client's
    closed steering, a subagent's cancel) ends a capture in flight. Each
    host keeps it in its own flag (`WorkerRuntime.turn_cancel_requested`,
    ACP's `turn_cancel`, `fx ask`'s interrupt, the subagent run's cancel),
    apart from the flag a steer or a subagent's report sets to interrupt
    the model, or an image or `$skill` sets to end the turn so it runs
    next: a follow-up sent during a capture leaves it running. The capture runs as a `std.Io` task that the turn's thread
    watches every 10 ms; on cancel the task is cancelled, which stops the
    git run in flight at once (safe_git ends its process group and passes
    the cancel on), and a capture that wrote no commit is recorded
    `unavailable` with reason `cancelled`. A cancel that reaches the
    capture outside a git run stops it at its next one, or at its
    deadline. A capture begun after the cancel, such as a cancelled turn's
    end capture, is recorded `cancelled` without running.

  **Why:** a capture belongs to its turn: it must survive a resume and a
  fork with it and never move the turn's streamed prefix. A start written
  only at the commit would vanish with a crash, which is when it matters
  most. An end written after the close could be lost while the turn still
  reads as finished. Inline items need no blob, which a turn not on disk
  yet cannot store (D44). **Alternative:** a `set` key per turn, which
  keeps only the newest value; a separate file next to the log, which a
  fork would have to copy and join back; the end in a line of its own
  after the close; or captures kept across a failed commit, which then
  land in the next turn.
- **D99 Decision:** each call a command makes through `fx mcp call` and
  the TUI shows as a row is saved, when it ends, as an `mcp_bridge_call`
  item in the open turn:
  `{"call_id":…,"request_id":…,"tool":…,"outcome":…}`, the shell call
  whose command made it, the bridge's request id, the MCP tool's name, and
  `completed`, `failed` or `cancelled`. It never holds the call's
  arguments or its result. A resume shows the row again right after its
  shell call's row, so the compact view groups it as it did live.
  - **Write:** the item goes out on its own write, outside the streamed
    pieces, as `tool_running` (D28) and `recovery` do, and that write takes
    the session's lock as every write does
    (`tests/tla/session/SessionWrite.tla` NoStaleRemoval). The shell call
    is still running, so its turn is open. With no turn open, or when the
    write fails, the row is logged as dropped and the call goes on.
  - **Who writes:** only the TUI, which is the only host that shows the
    rows. A subagent, ACP and `fx ask` save none.
  - **Reading:** a record is read with its unknown fields ignored, and one
    whose strings aren't short, valid UTF-8 without control characters, or
    whose outcome this fx doesn't know, is left out with a trace line. A
    record whose shell call the turn no longer holds, such as after a
    compaction, shows no row. A turn closed as superseded loses its
    records with it.
  - **Interrupted turn:** when the user cancels a turn while the command
    runs, the resume draws the cancelled command's row and the call's
    rows after it, as live. A command that saved no output keeps its row
    through D100.
  - **Older fx:** an fx from before D99 leaves the item out (D17).

  **Why:** the rows existed only in the live screen, so a resumed session
  showed the command without the calls it made. The name and the outcome
  are what the row shows, so nothing more is kept.
  **Alternative:** save the arguments too, which can be large or hold
  secrets; or carry the records in the turn's execution and save them
  with the shell call's result, which reaches the agent loop and every
  host's saved state for rows only the TUI shows.
- **D100 Decision:** when the user cancels a turn while a command runs
  and the command saved no output, such as one cancelled before it
  printed anything, the turn saves a `cancelled_command` item right
  before its `interruption`: `{"call_id":…}`, the call whose command was
  cancelled. A resume then shows the command's row as live, with no
  output under it. A command that saved output keeps its row through the
  `interruption`'s replay and artifact refs as before, and gets no item.
  - **Write:** the item goes out in the turn's commit, with the
    `interruption` it comes before, so it takes the session's lock with
    it (`tests/tla/session/SessionWrite.tla`). The `interruption` piece
    keeps the same bytes.
  - **Reading:** the replay keeps the call id until the `interruption`
    ends the turn, and gives the turn a cancelled command with no output
    only when the id is the turn's own call. An item it can't read, or
    one for another call, is left out with a trace line, and the turn
    reads as before D100.
  - **Row:** the resumed row gets the live row's command text and label,
    so the compact view shows the command by its short name, such as
    `Cancelled touch, sleep`, never its full line.
  - **Older fx:** an fx from before D100 leaves the item out (D17) and
    shows the turn as before, with no command row.

  **Why:** the `interruption` named only the saved output, so a command
  that saved none left no trace of its row, and a resume showed only the
  turn's cancellation.
  **Alternative:** a new field in the `interruption` piece, which an
  older fx's strict reader rejects with the whole session; or treating
  every interrupted turn with a command call as a cancelled command,
  which also gives rows to calls that never ran a command.
- **D101 Decision:** when a `subagent` message makes a new subagent, the
  turn saves a `subagent_started` item right after the call's
  `tool_result`: `{"call_id":…}`. A resume then reads the call's row as
  `Started scout`, as live, and a message to a subagent that already
  existed as `Messaged scout`.
  - **Write:** the item goes out in the same batch as the `tool_result`
    it follows, so it takes the session's lock with it
    (`tests/tla/session/SessionWrite.tla`). The `tool_result` piece keeps
    the same bytes. Every host saves it, since any host's session can be
    resumed in the TUI.
  - **Reading:** the replay marks the turn's result of that call. An item
    it can't read, or one that names no `subagent` result of the turn, is
    left out with a trace line, and the row reads `Messaged`.
  - **Older sessions:** a session saved before D101 has no item, so its
    rows read `Messaged`, unless the saved result says the subagent was
    new.
  - **Older fx:** an fx from before D101 leaves the item out (D17).

  **Why:** the result the model reads is the same for a message that
  made a subagent and one that reached an existing one, unless other
  subagents were idle or the user had closed one of that name, so a
  resume could not tell them apart. Only the subagent host knows.
  **Alternative:** a new field in the `tool_result` piece, which an older
  fx's strict reader rejects with the whole session; new words in the
  result, which change what the model reads; or the first `child_spawned`
  of each child, matched to the call through the hash in its work id,
  which only a resume can read and the live screen cannot.
- **D102 Decision:** when the user cancels a turn while a `subagent` wait
  waits, the turn saves a `cancelled_wait` item right before its
  `interruption`: `{"call_id":…,"subagents":"lander"}`, the wait and the
  subagents its row named. `subagents` is left out when the host named
  none. A resume then shows the wait's row as live, `Stopped waiting for
  lander`.
  - **Write:** core fills it at the cancel site, which has the names the
    row showed. The item goes out in the turn's commit, with the
    `interruption` it comes before, so it takes the session's lock with
    it (`tests/tla/session/SessionWrite.tla`). The `interruption` piece
    keeps the same bytes. Every host saves it. Names that are long, not
    valid UTF-8, or hold a control character are left out.
  - **Reading:** the replay keeps the item until the `interruption` ends
    the turn, and gives the turn a cancelled wait only when the item names
    the turn's own `subagent` call. An item it can't read, or one for
    another call, is left out with a trace line, and the row names no
    subagent.
  - **Other cancelled calls:** a read, a fetch, an MCP call, or any other
    call that is no command keeps its row on resume from the saved call
    alone, with no item: `Cancelled` and the call, as live.
  - **Not in the journal or checkpoints:** their codec rejects a key it
    does not know, and older fx read them, so a turn rebuilt from them
    shows the wait's row with no names.
  - **Older fx:** an fx from before D102 leaves the item out (D17) and
    shows the turn as before, with no wait row.

  **Why:** a cancelled wait has no result, and the names on its row come
  from the host, which the saved call does not hold, so a resume could
  show the row only without them.
  **Alternative:** a new field in the `interruption` piece, which an older
  fx's strict reader rejects with the whole session; or the names of the
  turn's last completed wait, which miss a subagent that started or ended
  after it.
- **D103 Decision:** `forkPoints` (D58) leaves out a turn whose user part
  a subagent wrote (`author` is `child`): the turn that a subagent's
  report or message opened. The `/fork` menu then lists only the prompts
  that the user or a parent agent sent. The turn numbers of the other
  prompts do not change, so a fork before a later prompt still holds the
  report's turn. The log saves the author as an `author` item after the
  user part (`{"by":"child"}`), and a resume reads it back, so the live
  menu and the resumed menu list the same prompts.
  **Why:** a report or message is agent output, not a prompt the user
  wrote, and picking it would put that output back in the input box as
  if the user had typed it. **Alternative:** filter in the menu by the
  report and message headers, which would also hide a prompt that the
  user pasted with such a header, and which a resume could read
  differently.

Settled for the toolbox menu (2026-11-27, so a resume does not rewrite a
cached prompt prefix):
- **D103 Decision:** a conversation sends one toolbox menu on every request,
  resumed ones included (`tests/tla/toolbox/Toolbox.tla` MenuFixed). The
  turn that renders it saves it, and a turn whose change note tells the
  conversation the toolbox changed saves what the note told.
  - **Save:** the turn that kept the menu saves its bytes, the lead and the
    menu as sent, with the hash of the entries it lists, as a
    `toolbox_menu` item. A turn that adds a toolbox change note saves a
    `toolbox_noted` item with the hash of what the toolbox held and the
    conversation's compaction count then. Both come right after the user
    item, before `runtime_context` (D94): the turn has them before its
    first step captures the runtime context, and every save of the turn
    carries them, so a streamed turn keeps its prefix. In the execution JSON
    they need schema version 13, written only for that turn, which names
    `runtime_context` too, null when the turn captured none; libfx versions
    the journal, checkpoint, and snapshot that hold it as D93 does. A v1 log
    never holds them.
  - **Compaction:** a compaction checkpoint keeps the menu in its payload's
    `toolbox_menu`, for fx's own summary and a provider's block alike, so a
    resume of a compacted session, which reads no turn before the
    checkpoint, still has it.
  - **Restore:** before a resumed conversation's first request, fx reads its
    history oldest to newest: a checkpoint sets the menu it kept, or none,
    and counts the conversation as told only what the menu lists, since the
    notes before it went with its summary, as one process does after a
    compaction; a turn that saved a menu sets it when none is set; and a
    turn's `toolbox_noted` sets what the conversation was told, unless its
    compaction count is older than the newest checkpoint's, as for a turn
    the compaction kept or cut. A recovered turn's first attempt counts as
    the newest turn. Without a saved menu, as in a session from before
    D103 or after a checkpoint without the field, the next request renders
    a menu and saves it. Clearing the conversation renders a new one, and
    a fork copies the turns with their items.
  - **Older fx:** an fx from before D103 leaves the items out (D17), ignores
    the payload field, and renders the menu again on resume, as it did.

  **Why:** the menu sits in the instructions, so a resume that rendered it
  from the skills and MCP servers configured then rewrote the cached prefix
  of every request after it, and providers that bind reasoning to what came
  before it dropped the conversation's reasoning.
  **Alternative:** keep the menu only in memory, which every resume, `fx ask
  --resume` and ACP `session/load` rebuild; or derive what a change note told
  from its text, which the note does not hold in full.

- **D104 Decision** (its key replaced by D110; its `-c` credit stands): a
  session's `updated_ms` is the `ts` of its newest activity line: `turn_started`, an `item`, `turn_committed`, or a
  `turn_interrupted` whose reason is not `crash`. `closed`, snapshots,
  settings, child repairs, and the crash repair and `set workspace` a
  resume writes are not activity, so opening a session and leaving it
  without a turn changes neither its age in `fx -r`, `/resume`,
  `fx sessions` and ACP `session/list`, nor its place in them. A close
  that interrupts a running turn counts, since the turn ran until then.
  - **Write:** the session moves `updated_ms` only for a batch that holds
    an activity line. An index write gives the host using the session that
    time as its `opened` entry only when that host worked in it through the
    handle: it created the session with its first turn or a fork, or wrote
    an activity line itself. An import's own lines and the manager's, such
    as the close that interrupts an imported turn, move the time but are no
    host's work; a host that works through the import handle after its
    publish is credited. Each
    turn's start writes the entry at once, one index line per turn, so the
    credit survives a crash before the close even when another window
    worked meanwhile, and its end writes it once more so the listed time
    and turn count are final without waiting for a close (D107). Opening a
    session, even another host's newer one, and
    leaving it without a turn changes no `opened` entry. `-c`
    (`.last_opened`) then picks the session the host last worked in, not the
    one it last opened.
  - **Read:** a resume, `peek`, and a rebuild find the newest activity line
    in the same backward scan that finds the newest snapshot; when only
    lines such as `closed` follow the snapshot, the scan goes on past it to
    the last turn. A session with no turn, such as a fork at turn 0 or a
    converted v1 session that never had one, uses its `created_ms`, in the
    open session's state and in the index as well.
  - **Formats:** the log, the snapshot, and the index keep their fields.
    An index entry an older fx wrote keeps its time until the session's
    next index write or a rebuild, and `opened` entries only grow, so an
    older open time stays until the host works in another session.

  **Why:** the newest line of any kind made a session that was only opened
  and closed read `now` and jump to the top of the list.
  **Alternative:** fold the activity time into the state and its snapshots,
  which adds a snapshot field, an older-snapshot path in verify, and a
  change to `ResumeSnapshot.tla`, for a time one backward scan finds.

Settled for reopened records (2026-11-28, so a resumed row names a saved call
as the live row did):
- **D105 Decision:** when a `read_tool_result` call reopens a tool call
  record that compaction saved (`T<n>`), by its ID, a search of it, or a
  later page, the turn saves an `opened_record` item right after the call's
  `tool_result`: `{"call_id":…,"kind":"read","target":"src/client.rs"}`, what
  the saved call did and the one argument that names it. A resume then reads
  the call's row as live, `Reopened earlier read of client.rs`.
  - **Write:** the tool reads the head of the same record, at most 8 KiB, to
    find the saved call's tool and arguments, and reports the kind and target
    beside its result; the result the model reads keeps its bytes. The item
    goes out in the same batch as the `tool_result` it follows, so it takes
    the session's lock with it (`tests/tla/session/SessionWrite.tla`). Every
    host saves it. A head with no whole arguments, a call no row names, or a
    target over 1 KiB saves no item.
  - **Reading:** the replay gives the item to the turn's `read_tool_result`
    result of that call. An item it can't read, with a kind it does not
    know, or one that names no such result of the turn, is left out with a
    trace line, and the row reads `Reopened an earlier tool call`. Only the
    item names a call: a `tool_result` piece that holds `opened_record`, or
    D101's `subagent_started`, fails as a piece with any unknown key does.
  - **Older sessions:** a session saved before D105 has no item, so its rows
    read `Reopened an earlier tool call`; fx reads no record on resume.
  - **Not in the journal or checkpoints:** their codec rejects a key it
    does not know, as for D102.
  - **Older fx:** an fx from before D105 leaves the item out (D17).

  **Why:** the result the model reads holds the record's first line only
  when the read starts at its first byte, and that line joins every argument
  into one, so neither a resume nor a later page could name the saved call.
  **Alternative:** a new field in the `tool_result` piece, which an older
  fx's strict reader rejects with the whole session; reading the record
  again on resume, which reads the disk for every reopened record before
  the transcript shows; or the record's first line alone, which reads `run
  git log /repo` for a shell call and `ws.ping src` for a search.

Settled for reasoning effort on GPT-6 (2026-11-27, so a changed effort does
not drop the cached prompt):
- **D106 Decision:** for a model that takes an effort change as a message
  (GPT-6 and later, `src/gateway/vercel_model_policy.zig` effortUpdates),
  every request names the session's first effort as its own `reasoning`, and
  a later change goes as an update message right before that turn's user
  message: an empty system message with
  `providerOptions.openai.reasoningEffortUpdate`, `medium` for a turn on
  the default.
  - **Saved:** each turn saves the effort it asked for, `auto` included,
    and the update it decided to send, in every save from the prompt's
    first. A v2 session writes a `turn_effort` item,
    `{"effort":"low","update":"low"}` (no `update` for none), right after
    the user item, ahead of any toolbox item (D103) and any
    `runtime_context` item: the save before the first request has it. In
    the execution JSON it needs schema version 14, written only for such a
    turn, which names every key version 13 names (`runtime_context`,
    `toolbox_menu` and `toolbox_noted`, null when the turn has none) and
    adds `turn_effort` and `effort_update`; a turn with toolbox records and
    no effort keeps version 13. libfx versions the journal, checkpoint, and
    snapshot that hold it as D93 does.
  - **Anchor:** the first effort a retained turn saved. A provider's
    compaction block saves the effort its request named
    (`reasoning_anchor`) and stands in for the turns it replaced; fx's own
    summary, or a block without one, starts again. With none, the current
    turn's effort is the anchor.
  - **Decision:** a turn decides once, when it starts, and every request
    sends each saved update as it is, so a kept turn keeps its bytes after
    any block (`tests/tla/compaction/ProviderCompaction.tla`
    NoDroppedReasoning, provider-compaction-mutation-kept-redecide.cfg).
    The model runs at the request's own effort and the updates sent after
    the newest block or summary: measured live on 2026-11-27, a block does
    not keep the effort the turns it replaced had set. So the turn sends
    an update when the effort it asks for differs from the last saved
    update after the newest checkpoint, or from the anchor when there is
    none (RunsAsAsked, provider-compaction-mutation-ignores-block.cfg).
    The decision and the writer check the same listed efforts: an update
    the model does not list is never sent and never counts. A resume that a
    later one replaced is never sent, so it never counts either.
  - **Compaction inside a turn:** fx compacts at a turn's first request,
    after the turn decided, or at a later request of the turn. A turn with
    none of its own steps after the new block or summary decides again
    against the new history. Its saved `turn_effort` item then no longer
    matches the one the prompt's save streamed, so its next save closes
    the open turn as superseded and writes it whole again; the session
    trace names that a stream mismatch (`session_adapter.zig`
    streamedPrefix).
  - **Known gap, accepted:** a turn whose steps the block kept
    keeps its bytes and does not decide again. When the update that set
    its effort was in a turn the block removed, the rest of that turn runs
    at the anchor's effort, not the one it asked for (the model's `stale`
    case; `tests/e2e/provider-compaction.test.ts` "a GPT-6 block that keeps
    the running turn's steps leaves the rest of that turn at the anchor,
    and the next turn decides again (D106)"). The next turn decides
    against the block and the kept turns and runs as asked. Sending
    the update after the kept steps needs a live provider check.
  - **Model picked for a refused request:** when the person picks another
    model, with an effort and a speed, for a request the old model refused,
    and none of the turn's steps has a reply after the newest checkpoint,
    the turn decides again for the picked model, as after a compaction
    (`tests/tla/compaction/ProviderCompaction.tla` PickBeforeReply). A model
    that takes effort changes as messages gets the anchor and the picked
    effort as the turn's update, checked against the levels fx reads for it
    then; any other model gets the picked effort as its own `reasoning`, and
    the turn saves no `turn_effort` item, as any turn on such a model. The
    turn's next save then writes it whole again, as above. A pick after a
    step with a reply keeps the turn's bytes, so on a model that takes
    effort changes as messages the rest of that turn runs at the effort the
    turn decided as it started.
  - **Recovery:** a recovered turn keeps the effort and update its first
    attempt saved.
  - **Refused updates:** when the model's own provider fails, the AI
    Gateway's fallback can refuse a request with update messages (HTTP 400
    `AI_UnsupportedFunctionalityError`). An agent request goes once more
    without them, naming the step's own effort (`src/core/recovery/`
    `tests/tla/recovery/Recovery.tla` DropsUpdatesOnce); a provider
    compaction request goes once more without them and with the same
    `reasoning`, so its block still saves the effort its request named
    (`text_completion.zig` compactWithProvider). An update message binds no
    reasoning: measured live on 2026-11-28 (round 12), GPT-6 kept an earlier
    turn's reasoning usable with the update before it removed. The turns
    keep their saved updates, and the next request sends them again.
  - **Not covered:** fx's own summary request keeps its
    least effort. Other models name the turn's effort, as before, and so
    does each request a turn sends to another model: a subagent's request
    that goes on on Claude after a wait gets its own effort and no update.
  - **Older fx:** an fx from before D106 leaves the `turn_effort` item out
    (D17) and names each turn's effort, as it did. It rejects execution
    JSON at schema version 14 (`session_codec.zig`
    parseExecutionMemoryWith), as an fx from before D93, D94 or D103
    rejects version 11, 12 or 13: it refuses that saved state and neither
    rewrites nor migrates it.

  **Why:** a changed `reasoning` made GPT-6 read none of the prompt from
  its cache and drop its earlier reasoning; the update kept the cache and
  lowered the reasoning as a real lower effort does
  (`tests/tla/prompt_context/PromptCache.tla` "effort",
  p6-mutant-effort-follows-current.cfg).
  **Alternative:** the current effort on every request, which rewrites the
  cache key; the update in the messages lane, which every other provider
  would get; or a field on the `user` piece, which an older fx's strict
  reader rejects with the whole session.

- **D107 Decision:** the index entry is a cache of what a listing shows of
  a session, and it says which log it came from. A listing re-reads a
  session's log only when the entry's stamp differs from that log's own
  length and modification time, so an entry a crash, a closed tab, or an
  older fx left behind is repaired by the next listing instead of staying
  wrong until that session is opened.
  - **Why the stamp, and not only a better writer.** The entry was kept
    right by guessing, on each append, whether that append had changed
    what a listing shows. A guess misses paths it does not name: a commit
    and a counted interruption wrote no entry, so an open session showed
    its turn's start time and one turn too few, and a close that never
    came, from a crash or a closed tab, left it that way for good. A cache
    that says what it was made from cannot be wrong for long, whoever
    wrote it.
  - **Write:** a turn's start still writes the entry at once, which is what
    credits the host for `-c` (D104); a turn's end now writes it too, so
    the common case costs no re-read. Nothing else writes between them but
    a turn's first message when it comes after the start (D110), so a long
    turn still writes two or three entries, not one per line.
  - **Read:** A crash can leave a published folder without its first index
    entry. `list` and `resolve` check the folder names against the index,
    including its tombstones. For a missing entry they read the log and use
    its summary even if the index still cannot take a write. Only the creating
    host and time are known for `-c` in this case. A v1 conversion does not
    count as work by the host that converted it (D104).
    For indexed sessions, `list` and `resolve` stat each live root's log, one stat per
    entry, and re-read the log of the entries whose stamp differs. The
    re-read is the same backward scan a resume does, and the entry is
    written again from it with the host times the index alone holds
    carried over. The work happens on the picker's worker, never on the
    input path.
  - **Formats:** the log, the snapshot, and the index keep their fields;
    a `put` gains `log` and `log_mtime`. An entry without them, as older
    fx wrote, is re-read once and then matches. A `rebuild` writes the
    same stamp.
  - **Failed repair:** a log that will not read leaves its entry as it is;
    `fx session recover` is where a damaged session gets fixed (D70).
  - **Model:** `tests/tla/session_manager/Catalog.tla` `FreshListing`
    holds that, at rest, every listed session shows the turn count its log
    holds, unless a crash dropped that write and no listing has read the
    log again yet; `EndTurn` owes the write, `Crash` records what it
    dropped, and `Repair` is the listing that reads the log again. Two
    planted bugs must break it: a turn's end that writes no entry, and a
    crash that forgets which writes it dropped.

  **Why:** the resume list is the one screen a person uses to choose what
  to go back to, and it showed times and turn counts that the sessions
  themselves did not hold. **Alternative:** write the entry at every
  message and every turn's end only, with no stamp, which is right until
  the first lost write and wrong forever after; or rebuild the index on
  every listing, which reads every log.

- **D108 Decision:** a turn the person cancels gets a durable mark,
  `turn_cancelling{turn}`, the moment fx takes the cancel, and fx says the
  turn is cancelled only once that line is synced. No later start continues
  a marked turn, whatever ended fx: a close, a signal, the end of input, a
  crash, `kill -9`, or a power loss after the sync.
  - **Hosts:** `fx acp`, `fx ask`, libfx's in-process core, and the
    terminal app write the mark, and every subagent's turn writes it in the
    child's own log. The terminal app says "Cancelling…" until the mark is
    synced, then "Cancelled". The libfx journal does not write it yet.
  - **Not a cancel:** the terminal app's `/quit` writes no mark. Only the
    person's cancel (Esc, a cancelled question or approval, a subagent
    card's cancel) or a parent's cancel of a child's work marks a turn.
  - **Write:** the host's thread that takes the cancel (the ACP reader,
    the terminal's input, `fx ask`'s signal handler, a parent's stop of a
    child's work) only sets the turn's cancel
    flag and wakes one thread of the session adapter's own, the cancel
    marker, which appends the line and syncs it. No input or render path
    waits on the disk (`RULES.md` H3). A close (a signal, the end of
    input, or an exit) wakes the marker too and waits for every cancelled
    turn's mark, all of them within one shared wait of at most a second
    (`io_mod.close_wait_ms`), and it writes neither a clean record nor
    `turn_closing` for them. A cancel that comes after the close marked the
    turn `turn_closing` loses to the close: the turn gets no mark, and the
    next start continues it (`HeadlessClose.tla` `LateCancelLoses`).
  - **Rules:** only inside an open turn, once per turn. The turn stays open:
    the partial reply and the tool results that come after the cancel are
    still its pieces, and its own end, `turn_interrupted{reason: cancel}`
    from the turn's thread, comes last. One writer still ends the turn: the
    host, or the manager at a close or a reopen, which writes `cancel` for a
    marked turn instead of `closed` or `crash`.
  - **Durability:** a durable-class line, synced in the batch that holds it
    (D3). The commit point of the cancel is that sync: before it, a kill or
    a power loss loses the cancel, and fx has not said "cancelled" yet.
  - **Older fx:** an fx without the kind skips the line, as it skips every
    unknown kind, and sees an ordinary open turn, which it continues. That
    is the downgrade limit.
  - **Model:** `tests/tla/session_manager/TurnLifecycle.tla`
    `MarkInsideTurns` and `MarkedTurnEndsCancelled`, with planted bugs for
    a second mark, a reopen that ends a marked turn as a crash, and a close
    that ends it as closed; the hosts' side is
    `tests/tla/recovery/HeadlessClose.tla` `CancelKept`, `CloseKeepsCancel`,
    `NoCleanAfterCancel` and `LateCancelLoses`.
  - **libfx journal:** a libfx session with a host journal records the same
    fact in the journal, as the event `turn_cancelling` (journal version 6,
    which an older libfx refuses as newer), sent from the ACP reader before
    the turn's cancel flag is set, and only while a progress is on record.
    fx does not wait for it, since after a cancel it refuses every request
    to the host: the host stores events in order, and the turn's `result`
    waits for every event the turn sent, so it says "cancelled" only once
    the mark is stored. A resume of a marked turn, or one whose host holds
    the cancel (`_meta.fx.cancelled`, a durable session's log), ends it as
    cancelled with no model request. No snapshot is taken while the mark
    stands. Model: `tests/tla/sdk/CancelMark.tla` `CancelledTurnNeverSent`
    and `SaidAfterMark`.

  **Why:** the turn's own end comes only when its thread reaches it, after
  the stream stops and the tools end, so a kill or a close before then left
  the cancelled turn open, and the next start continued it. **Alternative:**
  the close waits for the turn's own end, which a kill or a power loss
  before it still loses, and which waits as long as the slowest tool; the
  close writes the turn's end itself, which gives the end two writers; or
  the cancel ends the turn at once, which loses the pieces that arrive after
  it.

- **D109 Decision:** ACP's `session/load` and `session/resume` try the
  writer lock once (`lock_wait_ms` 0, as D38's picker does), and their
  Busy answer names the holder's PID as `data._meta.fx.holderPid`, read
  with one more try of the lock (`lockStatus`). A PID that cannot be read
  is left out; the answer is still Busy. Every other resume keeps the 2 s.
  **Why:** the desktop app waited 2 s to learn that a chat was open in
  another fx. An fx that is exiting still holds the lock for a few ms, so
  one try can say Busy just before the lock frees; the app watches the PID
  with a kernel exit event and loads again the moment it exits, so it
  never needs fx to wait. **Alternative:** keep the 2 s, which the app
  shows as a frozen chat; or a shorter wait, which still delays every busy
  answer and still races an exit. No TLA+ change: `WriterLock.tla` models
  Busy as `Open` being disabled while the lock is held, with no clock, and
  `LiveSessions.tla` already checks an open with no wait
  (`live-witness-open-fails-on-scan.cfg`, `Wait = 0`) and the lock try
  that `lockStatus` makes (`ScanHoldsOneTry`).
- **D110 Decision:** a session's `updated_ms` is the `ts` of its newest
  message: an `item` whose `type` the host names as a message. fx names
  `user`, `assistant` and `steering`
  (`session_adapter.message_item_types`); a subagent's report reaches its
  parent as one of those. Turn lines, tool calls and results, recovery
  notes, `closed`, settings, the crash repair, and the `turn_started` a
  resume writes to send a cut-off turn again are not messages, so none of
  them moves a session's age or its place in `fx -r`, `/resume`,
  `fx sessions` and ACP `session/list`. A session with no message uses its
  `created_ms`. This replaces D104's key; D104's credit for `-c` is
  unchanged, so a host still gets its `opened` entry for any activity line
  it writes, and that entry holds the session's message time.
  - **Names:** the host passes the names in `InitOptions.message_types`.
    The manager compares an item's `type` with them and keeps no list of
    its own (D17); with none named, every session lists at its created
    time.
  - **Write:** a batch moves `updated_ms` only when it holds a message. A
    first turn with no message lists at its created time, in the open
    session as on a read. A turn's start writes the index (D104); when the
    turn's first message comes in a later batch, as a prompt too large to
    inline is written, that batch writes it once more, so the `opened`
    entry holds the message's time even if fx dies before the turn ends.
  - **Read:** a resume, `peek`, and a rebuild find the newest message in
    the backward scan that finds the newest snapshot, parsing only `item`
    lines; when no message follows the snapshot, the scan goes on past it.
    A damaged item behind the snapshot, which open never reads, is not a
    message and the scan goes on; a damaged frame there ends the search,
    and the session lists at the newest turn line the scan saw. Damage
    after the snapshot is damage, as before.
  - **Formats:** the log and the snapshot keep their fields. A `put` gains
    `updated_key: "message"`. An entry without it, as an older fx wrote,
    holds the time of its newest activity line, so its stamp proves nothing
    about its time: the next list re-reads its log once, as D107 does for
    an entry with no stamp. An older fx ignores the field.
  - **Model:** no model holds the key. `Catalog.tla` folds the entries a
    session writes and is indifferent to which time they carry.

  **Why:** the newest activity line counted bookkeeping as work. A session
  that retried a model call moved itself up with every recovery note, 61 of
  1,461 roots in one real index listed at a tool or recovery line, and a
  resume that sent a cut-off turn again moved the session to the top with
  no new word from anyone. The list is where a person finds the
  conversation they want, and a conversation's time is when it last said
  something. **Alternative:** the manager keeps fx's names, which ties it
  to fx's message model (D17); a field on each line that says whether it is
  a message, which changes the log format for a fact the type already
  holds; or a time written by fx outside the manager, which a crash or an
  older fx leaves wrong.

- **D111 Decision:** the list counts a turn that a later turn continues
  once. fx sends a turn a crash cut off again, and continues a turn it
  yielded for an upgrade, as a new turn whose start holds an item the host
  names as a continuation (fx's `turn_continued`, D23). A session's listed
  `turns` is `committed + interrupted - continued`, where `continued`
  counts the ended turns that hold such an item. So a cut-off turn that fx
  sends again counts once, a cut-off turn followed by a new message counts
  as the two turns the person had, and a session reopened many times after
  crashes no longer gains a turn per reopen. `committed` and `interrupted`
  keep their meaning, so a fork still sees a cut-off turn as ended.
  - **Names:** the host passes them in `InitOptions.continuation_types`; the
    manager tags each folded line that holds one and keeps no list of its
    own (D17).
  - **Snapshot:** the state gains `continued`, written in every snapshot,
    and `open_turn_continues`, written only when true. A snapshot an older
    fx wrote has no `continued`; open then counts the continued turns in
    the lines before that snapshot once, with one forward read, so its
    count matches a full replay. Damage among those lines, which open never
    reads otherwise, gives none, the older count, and does not fail the
    open (D37). The next snapshot carries the count.
  - **Index:** a `put` gains `turns_key: "ended"`. An entry without it may
    count a continued turn twice, so the next list re-reads its log once,
    as for `updated_key` (D110).
  - **Model:** `ResumeSnapshot.tla` holds that a resume from the newest
    snapshot gives the state of a full replay. `continued` is folded and
    snapshotted like the other counts, and the older-snapshot count
    restores that equality, so the model's property is unchanged.
    `Catalog.tla` counts turns in the abstract and is unchanged.

  **Why:** a session cut off by crashes showed turns that never happened,
  one per reopen: "1 turn, but the session has 52 turns". **Alternative:**
  not count a turn a crash cut off, which undercounts when the person moves
  on with a new message instead; fold `interrupted` without them, which
  changes what a fork reads and what older snapshots mean; or leave older
  sessions wrong until their next snapshot, which keeps the wrong counts
  people already see.
- **D112 Decision:** a resume by id works in the folder the session last
  worked in, the newest `set workspace` or else line 1's, while that folder
  exists. The host reads it without the lock before it opens the session
  (`session_adapter.sessionFolderInProfile`, D37), and passes that folder to
  `open(.resume)`, so the session's `set workspace` changes only when the
  folder is gone or the person chooses another. Each such change shows a
  line that names both folders, and a gone folder never stops the open
  (`src/core/session/resume_folder.zig`). `fx ask --resume <id>` goes back
  to the folder before it reads its settings, since no terminal can answer
  a question there. `--resume last` and `-c` already choose only among the
  sessions of the current folder. Both folders compare as real paths, so a
  saved folder that is now a link to the current one is here. A run from a
  folder that is gone goes back to the session's folder while that exists,
  and else reports the missing folder as before. Paths the person typed,
  such as a relative `--add-dir`, keep naming what they named in the folder
  the run started in. A session only the older v1 format holds has no
  folder fx can read before its conversion, so it still opens here; its
  conversion is the exception to the rule. This narrows the Portability
  contract: sessions stay global, and a resume no longer moves one
  silently.

  The session picker (`fx -r`, `/resume`) asks instead. Its worker reads
  the folder before the open, without the lock, and a session that works in
  another existing folder, and that no other fx holds, ends the read with a
  question: Enter or y restarts fx as `fx --resume <id>` in that folder, n
  opens it here with the line that says it moved, and Esc goes back, as an
  arrow key, a scope change, or a list that loads again does. An edit or a
  paste changes nothing while it shows, as typed text does, so its answer
  acts on the row it asked on. While the question shows, nothing holds or
  moves the session. The restart is
  refused while another instance is open or a turn runs, which it would
  stop (`tests/tla/session_picker/SessionOpen.tla` NoMoveBeforeAnswer,
  AskHoldsNothing, NoRestartOverWork). A restart, not a move of the live
  app, because the app's folder is app-wide state that every instance
  shares, and only a launch reads a folder's settings, instructions,
  skills, hooks, and MCP servers. The restart keeps this launch's own
  flags, such as `--ask`, `--model`, or `--add-dir` (made absolute), but not
  `--instances`, and names last the permission mode the person chose in
  this run, with `/permissions` or its key, so a restart never trades a
  chosen mode for a saved or inherited one. A mode fx only started in is
  not named, so the session's own profile decides it as `fx --resume <id>`
  there would (`FolderRelaunch.restartArgs`, `Agent.permission_mode_chosen`). A mode the launch names wins over an
  agent profile's own, the launch profile's and the one a resumed session
  restores, as `--model` wins over a profile's model
  (`app_profile_runtime` `applyLaunchMode`), for every instance of the
  launch's own: the first, the `--instances` ones, a resumed group's, and a
  `/launch` with no profile name. An instance a `/launch <name>` starts runs
  in that profile's own mode, even when the name is the launch profile's,
  since the person named it (`app_instances_runtime` `Starter`).

  ACP stays client-led: a `cwd` that exists still wins on `session/load`
  and `session/resume` (D43), and one that names no folder opens a saved
  session in the folder `fx acp` started in, whatever folder an earlier
  session bound, instead of refusing, with the line that
  names both as an agent message after the replay, the channel of the other
  restore notices (`src/acp/sessions.zig` `sendGoneCwdNotice`); a session
  that is not saved, a restore while the folder `fx acp` started in is gone
  too, and `session/new` still refuse it.

  A terminal launch that names a session (`fx --resume <id>`, `fx -r <id>`,
  `fx session resume <id>`, or `fx -r <folder>` once it names an id) reads
  the folder the same way, one lockless peek of one session
  (`resume_folder.planLaunch`). A session of another existing folder that
  no other fx holds is not resumed at startup: fx opens the picker on every
  folder's sessions, and the listing that shows its row selects it and
  starts its open, as Enter does, so the same question shows there. When no
  listing can show the row, such as when the listing fails, fx opens the
  session here with the line that says it moved (`SessionOpen.tla`
  LaunchAsksWhenShown). A session whose folder is gone resumes here at once
  with the line that says so, and one another fx holds opens the picker on
  its busy row (D120). The launch's first prompt
  (`fx -r <id> "<prompt>"`) waits for the
  answer, and goes only in the launch's own session: `n` sends it there,
  and the restart passes it on as `fx --resume <id> -- <prompt>`. Another
  session the person opens gets it in its composer, unsent, as a picker
  that closes without an open does, and a restart into another session
  prints it to stderr instead of sending it, so nothing runs that the
  person did not choose and the prompt is not lost; it prints first, so a
  restart that then fails to start prints it too. An exit that does not run
  the restart, because it could not save the session or an update restarts
  fx instead, says the same once: the prompt it would have printed, how to
  resume the session from its folder, and that the prompt it would have
  sent was not sent. A bare `fx -r -- <prompt>`
  names no session, so its prompt is for none: it waits while the picker
  shows and goes to the composer of the session the person opens, unsent,
  and a restart prints it with the words that the launch named no session.
  A plain `fx "<prompt>"` whose picker opens before the prompt goes, such as
  with Super+R typed early, keeps the prompt for the new session the launch
  opened: Esc sends it there, a session the person opens gets it in its
  composer, unsent, and a restart prints it as for another session. A `/new`,
  `/clear`, or `/reset` that runs before the prompt goes, such as one a host
  passes on from keys typed while fx loads, replaces that session too, and
  the prompt waits in the composer of the one it opened, unsent. A host
  with no picker (fx-term.wasm) opens a fresh session for a bare `fx -r`,
  and for a resume it cannot open (a missing id, an empty `last`, or a session
  it cannot read, which the native TUI refuses at launch), and the prompt
  waits in its composer the same way. A launch prompt waits while any menu
  holds the composer as its search box, such as the agent list Ctrl+X opens
  in place of the picker, so it is never typed into a search; when the menu
  closes, it goes on as it would have. Closing the first instance while its
  launch prompt waits frees the prompt, and the instance that takes over
  says the prompt was not sent. A composer that already holds the person's
  own text, such as keys typed before fx started, keeps it, and a notice
  says the prompt was not sent (RULES D9). An update's restart
  (`--upgrade-relaunch`) never asks: it resumes the session it handed over.

  **Why:** a resume from another folder ran the conversation against the
  wrong tree, with that folder's instructions, skills, permission
  overrides, and project MCP servers, and moved the session there with no
  word. **Alternative:** keep moving the session to the current folder,
  which is how it worked, or ask on every resume, which a run without a
  terminal cannot do.
- **D113 Decision:** a session names two folders: `workspace_root`, the
  one in effect (the newest `set workspace`, else line 1's), and
  `origin_workspace_root`, the one line 1 names, where the session was made.
  Line 1 never changes, so the first folder outlives every move.
  - **Index:** a `put` gains `origin`, line 1's workspace. Every writer
    reads it from line 1: the session's own entry, a listing's repair, and
    `rebuild`. An entry without it cannot say where its session was made,
    so the next list reads its log again once, as D107 does for an entry
    with no stamp. An `origin` that is not text makes the line damaged, as
    a bad `parent` does. A listing reads only the index for it, so its cost
    does not grow per row (RULES P1).
  - **Older fx:** an older fx ignores the field, and its own entries and
    rewrites drop it; the next list of a newer fx reads those logs again
    once. The first list after the upgrade reads every root's log once, as
    after D110 and D111.
  - **State:** a resumed session's state and `fx session {id}` take both
    folders from the log they already read. `fx session {id}` named line
    1's folder as the one in effect before.
  - **Unrepaired entry:** an entry whose log cannot be read again keeps no
    origin, and the listing reports `origin_workspace_root` as null, not a
    folder it cannot prove.
  - **Converted sessions:** line 1 of a session converted from v1 holds the
    folder v1 had in effect at the conversion, so that is its first folder;
    v1's own origin is not carried over.
  - **Model:** no model holds the field. `Catalog.tla` models no folder
    fields, as for D110 and D111: line 1 is fixed when the session is
    published, and every writer takes the field from it.

  **Why:** `fx sessions --json` reported the folder in effect as
  `origin_workspace_root` for every v2 session, so once a session moved, the
  folder it was made in was gone from every listing. **Alternative:** read
  line 1 of each listed session, which changes no format but adds an open
  and a read per row; write the field only when the session moved, with a
  key that says its absence means no move, which saves some bytes per line
  for one more rule; or a separate index record, which an older fx reads as
  damage and deletes.

- **D114 Decision:** an open for writing counts what an older fx's newest
  snapshot lacks once, and writes it back. A snapshot without `continued`
  (D111) or without the open inputs, or a fork's copied one, made every
  open read the lines before it again, and every pending-input read scan
  the whole log, since a load writes no snapshot of its own.
  - **Count:** one forward read of the lines before the snapshot counts the
    continued turns and folds the input lines with the fold's own rules. A
    list read counts only the continued turns, as before; it never writes.
    Damage among those lines gives the older counts and no inputs, writes
    nothing, and leaves the scan to readers, as before (D37).
  - **Write:** `openResume` writes the state it opened as a snapshot right
    after the crash repair, under the flock and before any other thread has
    the session. A snapshot is a cache, so it takes no sync of its own; the
    close's covers it. A crash before that leaves a cut line, which the next
    open cuts and counts again. A write that fails (a full disk, a quota, an
    I/O error) is cut back to the log's end, which stays open, and reported
    (`snapshot_write_failed`); the open goes on with what it counted, and
    the next open writes it. Only a cut that fails too fails the open. A
    second fx waits on the flock (D38).
  - **Every snapshot:** the snapshot after an append's or an import's batch
    writes the same way. A write that fails is cut back and reported, the
    batch already written stands and is synced, and the next snapshot waits
    as long as after one that was written. Only a cut that fails too fails
    the append or the import.
  - **Gave up:** a fold that gives up on the inputs (past the cap, or a
    settle of an id no line accepted) writes `open_inputs_unknown: true`, so
    an open does not count them again for nothing. An older fx ignores the
    field.
  - **History:** the snapshot line sends nothing and starts no page, as a
    `closed` line, so pages, cursors and the newest-end marker are as before.
  - **Model:** `ResumeSnapshot.tla` `OpenEqualsFullReplay`,
    `UpgradesOnce`, `FailedWriteKeepsOpen` and `NoTornLineBeforeAnother`,
    over both `OpenWriteFails` and `SnapshotWriteFails`.

  **Why:** a long chat opened with three reads of its whole log, two of
  them for fields its snapshot lacked, on every open. **Alternative:** count
  without writing, which pays on every open; or write at the next append,
  which a chat that is only opened never makes.

- **D115 Decision:** a snapshot may name where a read of the subagent
  report lines starts, so a load reads only the lines after the last place
  where nothing was owed, not every report line from line 1.
  - **Place:** after the host folds the report lines on resume, it keeps
    the last line before which no work it started is open and no report is
    owed (`reports.lastQuietPoint`), or the line after the last report line
    when nothing is. Folding from there gives what folding from line 1
    gives, because the fold holds nothing else.
  - **Write:** `keepReportsFrom` writes a snapshot only when the place moves
    past the one kept, as a cache, the way D114 writes: a failed write is
    cut back and the session goes on. Every later snapshot keeps the place.
  - **Older fx and forks:** a snapshot without the field, an older fx's
    among them, reads from line 1, and the next resume keeps it. Lines an
    older fx writes later come after the place, so they never make it
    stale. A fork encodes its copied snapshots from its own fold, which
    keeps no place, and an open drops a place in a copied snapshot, one
    that names a line at or before the fork point, or one at or past its
    snapshot, and `keepReportsFrom` keeps none at or before the fork point,
    so a fork never reads its source's lines through a place.
  - **Unreadable place:** the place is only a cache, so a place in a shape
    this fx can't read (`[1,0]`, `[2]`, a negative or too large number, a
    string, `null`, an object) is dropped, never a reason to refuse the
    snapshot; every other field keeps its strict rule. A place
    that no longer starts a line reads from line 1, and the host forgets it
    (`forgetReportsFrom`), so the place its read keeps replaces it, at the
    same seq too, and the next open reads from there. Each drop is
    reported (`reports_from_dropped`).
  - **Model:** `ResumeSnapshot.tla` `ReportsFromMark` and
    `UnreadMarkReplaced`.

  **Why:** every load of a long chat with subagents read every report line
  from line 1 and kept them all in memory. **Alternative:** fold the owed
  reports into the snapshot, which needs the host's report rules in the
  manager and a new record an older fx reads as damage.
- **D116 Decision:** a fork takes the saved permission rules its source
  has when it forks, allows and denies, not the ones it had at the fork
  point. `/permissions remember` and `/permissions revoke` save the whole
  rule set as one `permissions` setting, at any time, so a fork that
  copied lines 2..S (D5) kept only what was saved by the end of turn S: a
  deny saved later was missing, and an allow revoked later came back.
  - **Write:** when the source saved its rules after S, the fork's first
    batch ends, after the copies' registrations (D97), with one more
    `permissions` line holding the source's newest value, read from the
    source's lines after S up to the first damaged line. The source is
    not written. Every fork goes through the manager's fork: `/fork` in
    the app, `fx session fork`, and `fx session recover`.
  - **Ids:** each rule keeps its id and the value keeps its next id, as
    the rules saved before S always did. The fork has its own setting, so
    a revoke by id changes only the session it runs in, and its later
    rules get ids after the copied ones.
  - **Session approvals:** `always` answers live only in the process
    that gave them and are not saved rules, so a fork does not take them.
  - **Model:** `Fork.tla` `ForkTakesNewestRules`, checked by
    `Fork.mutants.cfg`.

  **Why:** the person saved a rule for this conversation's work, and a
  fork goes on with that work, so a deny must hold there as in the
  source. **Alternative:** new ids in the fork, which keep nothing apart
  that the fork's own setting does not already, and change the ids of the
  rules before S; or copy the source's rules in each host that forks,
  which every new fork path would have to repeat.

- **D117 Decision:** a session log keeps blocks held past its end, so the
  open turn's cancel mark (D108) lands on a full disk
  (`tests/tla/turn_cancel/design/SPACE.md`).
  - **Reserve:** before each append the log makes sure the file holds the
    blocks for the batch and 4 KiB past it (`log.reserve_bytes`), asking a
    64 KiB step at a time: `fallocate` with `FALLOC_FL_KEEP_SIZE` on Linux.
    The file's length stays where the lines end, so no reader, an older fx
    included, sees the held blocks. A file system that has no such call, or
    refuses it for any reason but space, gets no reserve, and its log writes
    as before.
  - **Refusal:** when the disk cannot hold the blocks, the log refuses the
    batch before it touches the file, with the `NoSpaceLeft` cause (D29).
    The session is then failed as D40 says, with one exception: the log is
    whole, so the open turn's cancel mark alone still lands, once, in the
    reserve, and is synced. A failed sync and a failed cut leave the log's
    end unknown, and the session takes no mark after them, nor after a
    write that tore, which D123 cuts back. A snapshot the disk has no room for touches nothing, so it is
    skipped and reported, and the session goes on (D114).
  - **The mark:** a lone `turn_cancelling` batch may use the reserve
    whenever the disk refuses more, while the session is live too. Then
    every later batch needs new blocks.
  - **macOS:** off until APFS proves that a write into `F_PREALLOCATE`
    blocks and its sync land on a full disk. One switch turns it on,
    `apfs_reserve_proven` in `storage.zig`. Until then a macOS log keeps
    no reserve, and a cancel on a full disk keeps saying "Cancelling…".

  **Why:** a disk that refused every new block after a turn's first write
  lost the turn's cancel: the mark was refused, the session was failed, and
  a crash resumed the turn (`tests/tla/turn_cancel/TurnCancel.tla`
  `FullDiskCancelKept`, config `full-today`). **Alternative:** a cancel slot
  file beside the log, which is a second record of the truth that every
  reader must know (SPACE.md, option B).

- **D118 Decision:** a question that a stop left open is asked again when
  its turn goes on. A question is an `ask_user_question` call,
  direct or through `toolbox`, whose result was not recorded when fx
  stopped, so a resume answers it as one that may have partly run (D28).
  Asking has no effect outside fx, so asking again is safe (RULES.md D5).
  - **When:** a continued turn asks each such call of its newest step
    before its first model request, on every host that continues a stopped
    turn: the terminal's resume (`fx -c`, `fx -r`, the picker, after a
    kill, a crash, or a closed window) and ACP's `continueRecovery`. A
    control dir answer that waits for the call (the Mac app) answers it
    first, and then nothing is asked.
  - **What:** the same call, under the id and arguments the model gave it,
    goes through the host's own question path, so it gets the answer a live
    call gets: the terminal's box with the same questions and options in
    the same order, laid out for the terminal's size now; on ACP and libfx,
    which ask no one, the answer that no question can be shown. Drafts are
    not saved, so the box starts empty.
  - **Once:** no model request goes out before the answer. The answer takes
    the place of the may-have-partly-run result, and the save before the
    first request holds it, so a later stop keeps it and asks nothing. A
    stop while the question shows again leaves the call open, and the next
    resume asks again.
  - **Count:** before each question shows again, the continuation writes
    the turn as it stands, so its count of abrupt deaths reaches the log
    first, and with it every answer the step already holds: a control dir
    answer to another question of the step, which is acked and deleted once
    the turn is queued, and the answer to a question of the step that
    showed again before this one. A question that kills fx each time it shows still
    meets the crash-loop guard (`tests/tla/recovery/Resume.tla` `Rerun`),
    and a turn at the guard asks nothing. The continuation writes the whole
    turn (the copy format), since its answer replaces the one the stopped
    turn holds; the save after the answer writes a fresh copy of it, which
    keeps its count.
  - **Same call:** a question that `toolbox` ran is asked as the question
    itself, as the live loop runs it, and its answer comes back under the
    `toolbox` call. The answer gets a live answer's size limit and stored
    body (`max_tool_result_bytes`), and so does a control dir answer that
    waited for the call.
  - **Cancel:** Esc on the question cancels the turn, as it does live: the
    turn ends cancelled, and the next launch does not resume it. A turn
    cancelled before its question shows asks nothing and writes nothing.
  - **Subagents:** a subagent's question goes to its parent as a message,
    which is not safe to send twice, so a subagent's open call keeps the
    may-have-partly-run result. When the parent asks the person for it,
    that question is the parent's own and is asked again.
  - **Host tools:** only a call that runs fx's own question tool is asked
    again. A libfx host's own tool with that name may have effects outside
    fx, so it keeps its host's rule for running again (`onAmbiguous`).

  **Why:** the box closed with the window, and the resumed turn told the
  model the question may have partly run, so the turn went on without the
  person's answer. **Alternative:** show the box from the app before the
  turn is queued, which needs a second question path beside the worker's.

Settled for forking a chat as it stands (2026-12-11, after a person could
fork only before a prompt, which took the last reply away and put the
prompt back in the input box):
- **D119 Decision (amends D58):** `/fork`'s menu has one more row, `Fork
  at this exact point`, below the newest prompt, without a number, and the
  menu opens on it. It forks the session as it stands: the manager's fork
  point `.now` ends at the source's last line, before any damage, where no
  turn is open. So the fork holds every turn with its reply and tool
  results, and every line after the last turn, such as a `/model` change,
  a `/rename`, or a compaction, and it takes the preferences the source has
  now. A close line is never that end, since it is the source's and the
  fork writes its own. The input box keeps what it holds: nothing goes back
  into it. The rows above work as D58 says. While a turn runs, its lines
  are not whole, so the row does not fork: `/fork` does not open, and when
  a turn starts while the menu is open, such as one a subagent's report
  opens, Enter on the row says `/fork is available once the current turn
  finishes` and the menu stays. A subagent question the row asked closes
  then too, so it holds no key and covers no sign-in picker, and Enter
  asks again once the turn ends. `.now` moves as the session grows, so
  Enter on the row pins it: the manager names the line `.now` ends at
  (`forkPointLine`), and the question's subagents, the preferences, and
  the copied lines all read that line, `ForkPoint.line`, which is a fork
  point only while it is a line where no turn is open. A subagent that
  finishes while the question waits is then copied as it stood at the pin,
  with the outcome its registration says. `Fork.tla` already lets a fork
  end at any line where no turn is open, and `trace/ForkLog.tla`
  AtBoundary checks a kept fork's copied lines. **Why:** the last reply is
  part of what the person forks, and a fork that ends at a turn's end loses
  what was set after it. **Alternative:** a fork after the newest turn's
  end, which loses the lines after it; a fork of the finished part while a
  turn runs, which loses what the person sees that turn write; or reading
  `.now` again for each step, which let a subagent's copy and its
  registration disagree when it finished in between.
- **D120 Decision (amends D38, D112):** a terminal launch that names a
  session another fx holds (`fx -c`, `fx --resume last`, or
  `fx --resume <id>`) does not exit. When its open finds the session busy,
  after the launch's usual 2 s lock wait, fx reads the id the target names
  without any lock (`session_adapter.targetSessionId`) and opens the
  picker on it, as D112's launch does: in this folder for `-c` and
  `last`, which name only its sessions, and in every folder for an id.
  The listing that shows the row starts its open, which fails busy at
  once (D38), so the row says what `/resume` says for a held session.
  That busy row, in `/resume`, `fx -r`, and such a launch, takes keys as
  the folder question does: Enter tries the open again, `f` forks the
  session, and Esc goes back to the list. Typed text, an edit, or a
  paste changes nothing while it shows, so the search, and with it the
  row the key acts on, stays. `f` starts a picker open whose read first
  forks the session with `forkSession` (D5), which reads the source
  without its lock, and then opens the fork, off the UI thread as every
  picker open is. The fork works in the source's folder, so its open asks
  about that folder like any other (D112), and the restart names the
  fork. A fork that opens at once says it is a fork and how to resume
  the source; one opened after that question shows its title marked as a
  fork (D58).
  An Esc after the fork was made leaves it saved and closed, as
  `fx session fork` does. A launch prompt goes to the fork's composer,
  unsent, as for any session the launch did not name.
  `tests/tla/session_picker/SessionOpen.tla` models the fork (`Fork`,
  NoLockOnHeld) and the launch on a held session of this folder
  (`design-b-busy-launch.cfg`). **Why:** a second window on a session
  ended in an error with no way on; the person had to find the other
  window or start over. **Alternative:** keep the exit and name
  `fx session fork` in it, which leaves the person to copy an id and run
  two commands; open the session read-only, which fx has no mode for;
  or let `f` edit the search while the row shows, which forks when the
  person meant to search for a word that starts with f.
- **D124 Decision:** a listing's first page reads the recent file,
  `.index-recent` in the store's root, never the whole index
  (`src/core/session_manager/recent.zig`, `Catalog.recentPage`). The file
  keeps, for each workspace and for every workspace together, the newest
  256 root sessions as the folded index held them at one length of one
  `index.jsonl` file, each row an index `put` line with its checksum, and
  where a scope's rows stop being known (its boundary). Its header names
  that index file: its inode, the length folded (whole lines only), and
  the last folded line's length and CRC32C. A first page reads the
  header, one scope's rows, and at most 128 KiB of index lines appended
  since, folds them as `Index.fold` does, places no row past the
  boundary, and checks only the rows it returns: a gone folder is left
  out and a log that moved past its entry is read again, as `list` does
  (D107). The page also holds every later row with its last row's time,
  since the picker breaks equal times by the larger id and `list` by the
  smaller one, so each caller finds its own first page in it. When the
  file is missing, damaged, older, or names another index file, or rows
  past the boundary could fill the page or share its last row's time, the
  caller lists, and the trace says why (`recent_file_unused`). A full
  listing writes the file after its repairs, also when the store refused
  one of them, as while another fx holds `index.lock`: the file takes no
  lock, and a reader checks each row it shows against its log. fx's own
  rewrite of the index writes it for the new file; an append under
  `index.lock` folds its new lines into it once they pass 32 KiB, so many
  windows never push a reader past its bound. Writers write under a fresh
  name in `.tmp` and rename, unsynced: a kill leaves the old file, and a
  temporary file is swept with `.tmp`'s other entries. A write that
  fails is traced (`recent_file_not_written`) and leaves the old file. The file is
  derived: stable 0.0.20 lists only folders in the root and sweeps only
  `.tmp` and `.trash`, so it ignores the file, and when it writes the
  index, the stamp sends a reader to the index until a listing writes
  the file again. Three limits remain. A missing or damaged file, or
  more than 128 KiB of index lines that no writer folded in, as an older
  fx appends them, costs one full listing. A log that a crash left ahead
  of its index line outside the rows a page checks takes its place at
  the next full listing, as only a stat of every session would find it.
  A session folder that a crash left with no index line shows on a first
  page only once a full listing has seen it, as only a read of every
  folder would find it; the listing that follows the page shows it.
  `tests/tla/session_manager/RecentPage.tla` models it (`FirstPageExact`),
  and the law test in `catalog.zig` compares the fold with the whole
  index's on random histories. **Why:** the index lists sessions in no
  order, so a first page read from it read and parsed every line and
  stat'ed every session: 0.6 s with 60,000 sessions and 14 s with
  200,000 on the reference Mac, against a 5 ms limit (S4.10).
  **Alternative:** read `index.jsonl` from its end, which cannot prove
  the order of lines a conversion, a fork, or a repair appended; keep
  the catalog in memory after startup, which leaves the first open slow
  and costs every launch; or make the full pass faster, which stays far
  over 5 ms.

Settled for the check plain fx runs at every start (2026-12-14, after it
read the whole index and checked every session's log on the input path,
about 280 ms of CPU at 60,000 sessions and 1 s at 200,000):
- **D122 Decision (amends D107):** plain fx's check for an interrupted
  turn (`session_adapter.hasInterruptedTurn`) finds the session `-c`
  opens from only the index's last 256 KiB (`Manager.lastOpenedRecently`,
  `Catalog.resolveRecent`), by `resolve`'s own rule for `.last_opened`. It
  decodes only the lines there that can name the workspace, so it takes
  about 3 ms at most, when every entry names it. It
  takes each entry there as it is, reads no other session's log, lists no
  folder, and writes nothing; a session whose folder is gone is passed
  over without its tombstone. A session the app worked in long ago, or
  one the index never listed, as a crash between its publish and its
  first index write leaves it (D107), gets no hint until a listing or a
  turn writes its entry again. Every fx, an older one too, appends a
  session's entry at each turn's start and end (D104, D107), so a session
  the app worked in or that stopped lately is in that tail. A rewrite of
  the index, by compaction or `rebuild`, writes its entries oldest
  message first, `list`'s order reversed, and a host's open time is the
  message time it worked at (D110), so the tail holds the sessions worked
  in last after a rewrite too. It sorts with `list`'s own sort, since a
  second one grew libfx's addon by 22 KB. The fold does not depend on the
  order, and `Catalog.tla` lets a
  rebuild write any order. `fx -c`, `--resume last`, `fx sessions`, and
  the picker still read the whole index as D107 says. **Why:** the check
  runs at every launch, and RULES P1 does not let its cost grow with saved
  sessions. **Alternative:** run the whole `resolve` off the UI thread,
  which keeps the input free but still costs every launch that CPU; a
  separate file of recent sessions that each index write keeps, which a
  stable fx that writes the index without it leaves stale; or a tail of
  1 MiB read by a second, lighter reader of the index format, which
  reaches further back for a second rule of how a line reads.

- **D123 Decision (amends D117):** an append whose write tore, as on a
  full disk, a file-size limit, or an I/O error, is cut back to where its
  batch began (`Log.cutBack`), as D114 cuts back a snapshot, and the
  session is then failed as D40 says. A later open finds none of the
  batch's lines, so a batch lands whole or not at all for every write
  failure fx lives through. The session still takes no cancel mark after
  a torn write, as D117 says, and a cut that fails too leaves the log
  down, so the next open cuts only its torn last line, as before. A
  `kill -9` or a machine crash inside the write can still leave a prefix
  of the batch. **Why:** a prompt's batch (`turn_started`, its `user`
  item, `input_delivered`) that a file-size limit cut after the item kept
  the item and lost the marker. The next launch continued the turn, so
  the prompt reached the model, and also put it back in the composer as
  not delivered, so Enter sent it a second time
  (`tests/tla/session/AcceptedInput.tla` `FailDelivery`, config
  `accepted-current-failed-write`). **Alternative:** settle a prompt by
  its id in the item line itself, which also covers a crash inside the
  write but changes the item format that every released fx reads.

- **D124 Decision (amends D28):** the batch that saves a step's calls as
  `tool_running` is synced before any of them runs, with the same sync as
  the one before each request (`syncWritten`). A sync that fails fails the
  turn before any tool runs, as a write of that batch that fails already
  does. **Why:** D28's record survived a kill of fx, whose written bytes
  stay in the kernel, but not a machine crash or a power cut before the
  next request's sync, which keeps only synced bytes (D3). The tool's
  effect stayed, the next launch read no running call, resumed the request,
  and the model ran the tool again with no word that it had run.
  **Cost:** one more sync per tool step, not per tool: 0.085 ms median on
  the test machine. **Alternative:** sync only before a tool that can change
  something, which needs a second rule of which tools change things at the
  sync, for a cost no measure showed; or keep D3's limit for tool calls.
  No TLA+ change: the specs model a kill, which keeps written bytes, and
  `SessionLog.tla` already models what a sync makes durable.

- **D125 Decision:** turns a compaction keeps without their reasoning stay
  that way across a resume.
  - **Save:** a compaction whose kept turns are sent without their
    reasoning (fx's own summary on a model that binds its reasoning, or kept
    turns holding such a model's reasoning; any later path that drops it in
    place, such as a refused block's fallback) sets `kept_reasoning:
    "dropped"` in its checkpoint payload. Other payloads have
    `"kept_reasoning": null`, as for `toolbox_menu` (D103).
  - **Restore:** a resume that reads such a checkpoint drops the reasoning
    of every raw turn it counts as kept (`kept_turns`, the turn running then
    included), so the requests after it send those turns as another model's
    are, and fx does not summarize them again
    (`compactor.keptReasoningToRefold` finds none). A fork copies the log,
    so it restores the same way.
  - **Older fx:** ignores the payload field, reads the kept turns with their
    reasoning, and summarizes them again before its first request, as it
    does today.

  **Why:** the reasoning a binding provider signed was written after turns
  the summary replaced, so it must not follow the summary; before this, the
  flag lived in memory only and every resume (each `fx ask` turn) summarized
  the kept turns again.

- **D126 Decision:** `set usage` no longer triggers its own `fsync` while a
  turn is open (`open_turn != null` after `writeBodies` folds the batch). It
  still syncs when no turn is open (between-turn usage confirmations and
  stopped manual compactions), and three paths that previously relied on it
  are synced directly: (1) `compacted` is added to `needsSync`; (2) CLI and
  ACP subagents wire `sync_session_log` to `child.syncWritten()` so pre-request
  and pre-tool syncs flush the child log too; (3) `markClosing` (when a turn is
  open) and `recordUsage`/`recordTotals` (when `closing` or
  `close_latch.marksBegan()`) call a best-effort `syncWritten()` because
  shutdown exits via `_exit` without calling `close()`. **Why:** the
  usage-recovery marker that originally required syncing every `set usage` was
  removed in D85; in-turn `set usage` is written in one positional `write()`,
  so `SIGKILL` keeps it, and the next turn durability point (next request,
  tool batch, compaction, turn end, closing mark, or close) makes it durable
  for power loss. **Tradeoff:** an abrupt power cut or OS crash mid-turn can
  drop unsynced in-turn `set usage` lines; `SessionUsage.tla` documents that
  its `Crash` action models `SIGKILL`, not power loss, and keeps `MaxOpen = 16`
  for compatibility with released versions.

- **D127 Decision (amends D103):** a message from the agent of another fx
  session has its own author, `peer`.
  It holds only what that agent wrote and what fx knows of its delivery,
  never words of either person (no `user_typed`, prompt, draft, history,
  file, or grant). `agent_frame.peerMessage` frames it as the subagent
  message header, then one JSON line that fx writes:
  `{"agent":"@<name>","source":"intercom","peer_id":…,"message_id":…,"message":…}`.
  The sender's text is a JSON string, so it adds no field, frame, or
  sender, and the frame refuses a field that is not UTF-8 or an empty
  name, address, or id, so every frame names its sender.
  - **Saved:** a turn a peer's message opened saves the frame as its user
    piece and the author item `{"by":"peer"}` after it (D103's item). A
    message that joins a busy turn saves the frame as steering, which
    keeps no author, so live and replayed steering both take the peer
    from the frame (`agent_frame.isPeerFrame`).
  - **Host-authored review intent (`#7749`):** while `agent_frame.peerMessage`
    itself holds only what the agent wrote (and is all that is ever persisted
    to `log.jsonl`), `SpoolMessage` may carry optional host-authored
    `user_intent` (single canonical `current_request` line only, no prior
    history) and `from_started_ms` strictly on clean user-opened `auto -> auto`
    same-workspace `hop == 0` sends; the receiver holds `user_intent` solely in
    memory for contextual `auto` review under a separate
    `sending_session_current_request` label (never inside
    `trusted_root_context`), never persists it, and drops it on local user
    steering or mode change.
  - **Read back:** no reader takes either for the user's words: not the
    safety review's trusted requests, not the composer's recall, not
    `/fork`'s menu, and not an ACP client's replay. The screen shows each
    as a message from `@<name>`, live and resumed, with no control
    character. A turn the author item names as a peer's whose text is not
    a frame fx can name a peer from shows as a message from "another
    session", never as the user's card. A compaction keeps steering after its cut as saved.
  - **Replay starts no work:** a launch never goes on by itself with a
    stopped turn a peer's message opened (`interruptedRequest` returns
    none). The turn stays in the history, and the person goes on from it
    with a message. A turn that yielded for an upgrade's restart is not
    exempt.
  - **Older fx:** the last stable release reads the author item `peer` as
    a subagent's and the frame as a subagent's message, so it reads the
    session, shows the sender, and never takes the text for the user's
    words. It does not know the replay rule, so it can go on with a
    stopped peer turn as it does with a subagent's (D108).
  - **Off by default:** fx writes peer session messages only when
    `experimental.walkie_talkie` is active in native `dev` builds (compiled
    out of `stable` and `libfx`), while remaining backward-compatible with
    `first_version = 1`. Reading one back does not depend on that setting.

  **Why:** a peer's words are another agent's untrusted output, and the
  only words with the user's authority are the user's (RULES S2). The
  subagent message header is the only frame the last stable release
  already reads as another agent's in steering, which keeps no author;
  any other header it would read as the user's steering. **Alternative:** a
  header of the peer's own, which names the sender better to the model but
  makes the last stable release take a busy peer message for the user's
  words; the subagent message path a parent reads today, which carries what
  the sender's person typed; or no busy delivery.

## Design Risks And Failure Behavior

- **Stale index.** A crash between publish and the index append hides a
  session until rebuild; `list` self-heals missing folders
  (`Catalog.tla`). A crash between a log's append and its index write
  leaves that entry behind its log, and the next listing reads the log
  again and repairs it (D107, `Catalog.tla` `FreshListing`).
- **Wrong snapshot.** Snapshots are derived and can be ignored; a test
  requires fold equivalence (`ResumeSnapshot.tla`). A state too large
  for one line gets no snapshot: the append succeeds, the diagnostic says
  so, and resume folds from the previous snapshot. Found in the API check:
  the error used to reach the host after its batch was written, skipping
  that batch's `fsync`.
- **Seq reuse after a machine crash.** Only a seq past a durability point is
  stable (`SessionLog.tla`).
- **Power cut on macOS (accepted by D3).**
  - The newest synced turns can be lost.
  - A rare damaged middle line opens the session read-only up to the last
    good line; damage older than the newest snapshot is found by `read` and
    `verify` instead.
  - The specs model only the guarantee a plain `fsync` gives: an fx or OS
    crash, or a power cut on Linux.
- **Unmodeled wasm locking.** wasm's single writer relies on the embedder
  honoring `expectedRevision`. `WriterLock.tla` models only flock; a buggy
  embedder store could allow two writers.
- **Converter correctness.** It must handle every v1 format still on disk,
  including children and interrupted turns, so it needs testing against real
  sessions.
- **A session continued in an old binary after conversion** keeps its newer
  turns only in the v1 copy (D16).
- **Two locations per session.** The session folder and the terminal folder
  (D13). A missed delete leaves an orphan terminal folder, which doctor
  removes.
- **Behavior changes.**
  - Creation at the first turn means a session-level `/model` or `/rename`
    before any prompt is not kept in the session.
  - An unused ACP session is not kept, and loading its id after a restart
    returns NotFound (D24).
  - Handles become hashes.
  - The E2E suite must pass unchanged, or each difference must be approved.
- **Hard links.** Same filesystem only, which holds inside the sessions root;
  a copy is the fallback.
- **Profile usage recovery.** The markers stay fx's. v2 sessions have their
  own folder, `~/.fx/usage-recovery-v2/{id}`, read by the same recovery,
  which compares the checkpoint's own time with the marker's instead of file
  times (D20). fx has since dropped these markers with its usage ledger.
- **Side folder retired (D27, D48).** A v2 session no longer has side files;
  older sessions move on their first writable open (D47). A move cut short
  leaves the side folder until the next open, and doctor removes folders
  whose session is gone. A missed terminal-folder delete is swept the same
  way (D45).

## Verification

- **Changed contract:**
  - unit tests at each level;
  - tests asserting every invariant of the matching spec;
  - TLC runs of every spec plus `mutants.py`;
  - a fold-equivalence property test;
  - trace validation of the code against the specs, where every trace from
    unit tests, the driver and the crash matrix must be accepted by
    `trace/validate.sh`. The hook contract is in `trace/README.md`;
    this ran in the standalone module, and fx's build compiles the hook out.
- **Integration:** a standalone driver running the four native host thread
  models through the API, plus a wasm host double over a fake `sessionStore`.
- **Failure:**
  - `kill -9` at every append and durability step;
  - a fault-injecting L0 that drops unsynced bytes and tears lines;
  - flipped bits for the checksum;
  - two processes contending for one session.
- **Migration:** the converter run against real v1 sessions from the current
  release, including children, interrupted turns and wasm snapshots; a second
  start converts only sessions created since.
- **Commands:** `fx session recover` on a session with a damaged middle line
  produces a writable copy up to the last good turn; the source is
  unchanged.
- **Permissions:** tests check `0700` folders, `0600` files and `0400`
  blobs, and refuse a
  symlinked session path.
- **Diagnostics:** every repair in the crash matrix emits exactly one
  diagnostics event.
- **Real path:** `./zig-out/bin/fx` exercised interactively, through
  `fx ask` and through ACP; the fx E2E session suite and
  `sdk/tests/test-term-session-resume.mjs`.
- **Regression:** the E2E suite; the startup benchmark unchanged.

## Implementation Freedom

- private names and the file split inside each level;
- allocator strategy;
- the JSON encoder;
- the backward-scan block size;
- fsync versus fdatasync on Linux;
- the blob threshold below the hard cap;
- the index rewrite threshold;
- the snapshot distance, tuned to 64 KB by the benchmark;
- test names and fixture layout.
