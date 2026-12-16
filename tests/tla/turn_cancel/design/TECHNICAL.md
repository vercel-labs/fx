# Cancel a turn: technical spec

README spec: `README.md`. Design and facts: `DESIGN.md`. Model: `../TurnCancel.tla`, design a.

## Problem

A cancel can come from the parent's stop or close, the person's Esc, `fx ask`'s Ctrl+C, or ACP's `session/cancel`, at any moment of a turn's life (`DESIGN.md` F2). Today the worker keeps the cancel as one bool, `WorkerRuntime.cancel_intent` (`src/core/agent/worker_runtime.zig:1069`), and the session guesses which log turn it is for from the last turn it was told about (`Session.watched_host_turn`, `open_host_turn`, `adoptOpenTurnLocked`, `src/core/session/session_adapter.zig:2369`, `:2372`, `:4750`). A later turn can also continue a log turn that another turn left open (`streamedPrefix`, `:4726`). The six reviews found 14 ways this cancels, marks, or shows the wrong turn (`DESIGN.md`, B1 to B14).

## Size

One change of about 1,200 lines with tests. It touches `session_adapter.zig`, `worker_runtime.zig`, `app_agent_runtime.zig`, `app_worker_runtime.zig`, `cli_ask.zig`, `acp/sessions.zig` through `session_sink.zig`, `agent_adapter.zig`, and `request_recovery.zig`. No new module, no new dependency, no change to the session log's line format.

## Behavior

| Input | Output |
| --- | --- |
| Esc while turn 7 runs | turn 7 stops; the log gets `turn_cancelling` in turn 7's log turn; the screen says "Cancelling…", then "Cancelled" once that line is synced |
| The parent stops work W while turn 7 (W's) waits behind turn 6 (the person's) | turn 6 runs on; turn 7 begins stopped and sends no request |
| Esc on turn 7 before its first write | turn 7's first write carries its own open and its `turn_cancelling`; turn 6's log turn gets no mark |
| Turn 7's mark fails to write (full disk), then turn 8 writes | turn 8's batch closes turn 7's log turn as cancelled, then opens turn 8's; "Cancelled" shows for turn 7 once that batch is synced |
| Turn 7 left its log turn open with no mark (its commit failed), then turn 8 writes | turn 8's batch closes it as superseded, then opens turn 8's |
| `kill -9` after "Cancelled" for turn 7, then `fx -c` | turn 7 does not resume |
| `kill -9` while turn 8, never cancelled, runs after a cancelled turn 7, then `fx -c` | turn 8 resumes |
| Esc, then `/new` | the new screen shows no notice for the old turn; the old session keeps the cancel |

## Interface

Decided: these replace `Session.watchCancel`, `watchCancelSynced`, `cancel_intent`, `cancel_synced`, `watched_host_turn`, `open_host_turn`, and the worker's `cancel_intent` and `cancel_mark_synced`.

```zig
// src/core/session/turn_marks.zig: one per agent, owned by its host, which
// outlives every session the agent writes. `turn` is a host turn id, never 0.
pub const TurnMarks = struct {
    /// Asks for `turn`'s cancel mark and wakes the marker. No lock, no
    /// allocation: atomic stores and one write(2), so a signal handler may call it.
    pub fn request(self: *TurnMarks, turn: u64) void;
    pub fn requested(self: *const TurnMarks, turn: u64) bool;
    /// `turn` can never resume: its end, its mark, or the close of its log
    /// turn by another turn's write is synced. Lock-free.
    pub fn isFinal(self: *const TurnMarks, turn: u64) bool;
};
pub const closed_by_another_turn_is_final = true; // Q2, the one place

// session_adapter.zig
pub fn watchTurns(self: *Session, marks: *TurnMarks) void;
/// The writes from now on are `turn`'s; the owner changes only when the
/// write that opens a log turn lands.
pub fn turnBegins(self: *Session, turn: u64) void;
/// A commit that can land after its next turn began names its own turn.
pub fn commitTurnOf(self: *Session, host_turn: u64, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: ?CaptureTurn) !void;
pub fn prepareTurnOf(self: *Session, host_turn: u64, turn: *types.HistoryTurn) !void;
```

The worker's kept cancel calls `turn_marks.request(id)` in the same locked step that cancels or records the stop (`WorkerRuntime.stopTurn`, `cancelRunningTurn`, `cancelTurnOnScreen`, `cancelApprovalWait`). Each host calls `turnBegins(id)` before the turn's first write: the app (`app_agent_runtime.zig:1677`), `fx ask` (`cli_ask.zig:1246`, `:3120`), ACP through the session sink (`acp/sessions.zig:1573`, `session_sink.zig:565`), and a plain subagent run (`agent_adapter.zig:707`, `:719`). `AgentRuntimeDeps.cancel_intent` (`deps.zig:382`), which request recovery reads to save no clean record at a close (`request_recovery.zig:377`), becomes a query of the running turn's own kept cancel, so a later turn never reads an earlier turn's cancel. The screen's notice keeps its turn and asks `turn_marks.isFinal(turn)`; a session switch drops it, and an earlier turn's notice waits for its close in a second slot (Q2).

## Rules

Each rule is an invariant of `../TurnCancel.tla`.

- A cancel stops only the turn it names (`StopOnlyItsTurn`).
- A cancel of a turn that runs or waits reaches that turn (`StopReachesItsTurn`).
- A stopped turn sends no request after the stop (`NoSendAfterStop`).
- A `turn_cancelling` line lands only in a log turn whose owner was cancelled (`MarkOnlyCancelled`).
- A synced mark is reported for the log turn's owner and no other turn (`SyncedMarkNamesItsTurn`).
- "Cancelled" shows only for a turn that no launch can resume (`ShownCancelKept`).
- A notice shows only on its own session's screen (`NoticeOnItsScreen`).
- A turn nobody cancelled resumes after a crash (`UncancelledResumes`).
- A turn whose cancel is synced never resumes (`CancelledNeverResumes`).
- One open log turn has one owner, and a write for another turn never continues it.

## Edge cases

| Case | What happens |
| --- | --- |
| Stop before the work's prompt exists | the stop is kept for the work and applies to its turn at the take (B1, B7) |
| Stop while the turn waits in the queue | the take begins it stopped; it sends nothing (B5) |
| Stop while another turn runs ahead of the work's | the running turn goes on (B6) |
| Stop and the turn ends at the same time | one locked step: either the turn is cancelled or it ended; no later turn is hit (B10) |
| Cancel before the turn's first write | the mark goes into that write (B13) |
| First write fails (out of memory) | the log and its owner stay as they were; the request waits for the next write (B14) |
| Disk fault (D40) after the cancel | no write lands; the notice stays "Cancelling…". A full disk on Linux still takes the mark, in the log's reserve, and the notice says "Cancelled" (D117) |
| The turn's end fails to save | no "Cancelled" until a mark or a close of its log turn is synced (B4, B8) |
| A marked log turn is still open when the next turn writes | the next write closes it as cancelled; it never continues it (B12) |
| An unmarked log turn of a failed commit is open when the next turn writes | the next write closes it as superseded (B11) |
| Crash before the mark is synced | the turn may resume; it never showed "Cancelled" |
| `/new` or `/resume` after Esc | the old notices drop (B3) |
| Close or shutdown | every turn of the agent ends; each kept cancel asks for its own turn's mark |
| Resume of an open log turn from the last run | the first turn that continues it takes it over |

## The model and the code's bounds

`TurnCancel.tla` keeps the asked-for marks as a set with no bound (`markReq`), and its failed writes can succeed later (`MarkSync(FALSE)`, `FirstWrite(FALSE, _)`). The code matches it this way:

- A failed mark write leaves the turn unmarked, and the marker's next scan writes it, as `MarkSync(FALSE)` lets the model try again. Test: `session_adapter.zig` "a cancel whose mark fails to write is kept past more requests than the record holds, and its mark lands once writes work (D108)".
- The host's record holds 16 requests (`turn_marks.zig`, `capacity`). The session copies its open log turn's owner's request the first time it sees it (`Session.open_mark_asked`), so a request for a turn that has written is never lost to the bound. When the record is full, a final turn's request gives way first.
- Gap the model does not have: more than 16 requests of one agent whose turns are not final and have written nothing can drop the oldest of them before its turn's first write. That turn has no log turn yet, so nothing resumes it, and the worker's stop of it (`stopped_turns`, which grows as needed) still stops it. If it then writes before its end, its log turn opens without the mark, and its screen keeps saying "Cancelling…" until its end saves. The same holds for a request of a final turn that a later request pushed out and whose turn then opens a new log turn (`clearFinal`).
- Gap the model does not have: the model's failed write can succeed later. In the code, only a failure that leaves the session writable, such as out of memory, can: a disk fault poisons the session's store (D40), so no later write lands until the next launch. A turn whose mark never landed never showed "Cancelled", so its resume after a crash keeps `ShownCancelKept`. On Linux D117 closes this gap for a full disk: the log keeps a reserve past its end, a write that the full disk refuses touches nothing, and the mark still lands in the reserve (`SPACE.md`). The model's `full-today` config shows the gap (`FullDiskCancelKept`), and `full-reserved` the reserve. macOS keeps the gap until APFS is proven.

## Not in scope

- The session log's line format and the session manager's fold (D108 stays as it is).
- How a request retries (`src/core/recovery/`).
- The approval and question screens, except that their cancel goes through `cancelApprovalWait`.

## Constraints

- Copy the id-named stop from `WorkerRuntime.stopTurn` (`worker_runtime.zig:1569`) and the take from `beginPromptTurnCancelsLocked` (`:1617`). Keep them.
- Keep the `cancel requested processing=` trace line; four E2E tests wait for it.
- `TurnMarks.request` must stay safe in a signal handler (`cli_ask.zig`'s Ctrl+C).
- No input thread waits for the disk (RULES.md R2.1).
- Do not touch `src/core/recovery/` or the session manager, but for the log's reserve for the cancel mark, which Pranit approved (D117, `SPACE.md`).

## Done when

- [ ] `tests/tla/turn_cancel/check.sh` passes: design a holds every rule, and each `current-*.cfg` breaks its rule.
- [ ] `tests/tla/recovery/check.sh` passes (Resume.tla `ShownCancelKept`).
- [ ] `zig build test -Dtest-filter=<name>` passes for each test in `PLAN.md`, and each failed on `79825aadd` first.
- [ ] `cd tests/e2e && FX_SOUND=0 bun test sessions.test.ts tui-interrupt-recovery.test.ts` passes.
- [ ] `FX_SOUND=0 bun test ./tests/tla/drivers/tui_close/cancel_mark.test.ts` passes.
- [ ] `node sdk/tests/test-native-core-cancel-mark.mjs` passes (ACP and libfx keep the cancel).
- [ ] `zig fmt --check src/` passes.
- [ ] `./zig-out/bin/fx`: Esc on a running turn shows "Cancelled", and `fx -c` after `kill -9` does not resume it.

## Open questions

- Q1, for Pranit: on a full disk, the next prompt closes a crashed turn's failed continuation as superseded. The macOS grid row in `sessions.test.ts`, "a session crashed-mid-tool, entered by app", checks that no log holds `superseded`. May that row accept one?
- Q2: a turn that only another turn's open closed shows "Cancelled", because it can never resume. Is that right?
