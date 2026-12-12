# Design: the cancel and stop of a turn

The whole flow, from first principles, after six rounds of fixes (#4562, #4863, #4922, #5089, #5232, and #4922's own) each failed its deep review. The code cited is `origin/main` at `79825aadd`, which has all of them. The model is `../TurnCancel.tla`, and `../check.sh` runs it.

## Goal

When the person or a parent cancels a turn, exactly that turn stops; the cancel is saved; and that turn never sends a request again: not later in the same run, and not after a resume, a crash, an out-of-memory error, or a full disk.

## Facts

Each line is a fact, not a habit. The question "is this true, or only how we do it now?" is answered beside it.

| # | Fact | Why it is true |
| --- | --- | --- |
| F1 | One agent's worker runs one turn at a time, and that turn can be the parent's work, the person's own prompt, or a report. | A subagent's screen takes the person's prompts, and its own children send reports (`managed_owner.zig`, `tool_host.zig`). |
| F2 | A cancel can come at any moment of a turn's life: before its prompt exists, while it waits in the queue, at its take, while it runs, after it ended, and after its end failed to save. It can come from another thread. | The parent's stop runs on the slot thread, Esc on the main loop, `fx ask`'s Ctrl+C in a signal handler. |
| F3 | Every write can fail: out of memory leaves the session usable, and a disk fault poisons it (D40). A failed write leaves nothing on disk. | `commitTurnLocked` fails before its batch lands on out of memory; a store fault makes the manager refuse later writes. |
| F4 | fx can die at any instant. Only synced lines survive, and the next launch resumes an open log turn unless a `turn_cancelling` line is in it (D108). | `kill -9`, power loss; `session_manager` folds `open_turn_cancelling`. |
| F5 | A `turn_cancelling` line ends the whole open log turn as cancelled, also what a later turn wrote into it. | `system-design.md` D108: the turn "keeps taking items until its own end", and the manager ends it with `cancel`. |
| F6 | No input thread may wait for the disk. A cancel only asks; a thread of its own writes the mark. | RULES.md R2.1; the cancel marker. |
| F7 | "Cancelled" is a promise: no launch continues that turn. | Resume.tla `ShownCancelKept`. |
| F8 | A screen shows one session; a notice belongs to the session of its turn. | `/new`, `/resume`. |

## Assumptions dropped

- "The cancel belongs to the running turn." It belongs to the turn it names. Every round that read "the running turn" later (a flag the take clears, a latch by count, a poll, a read then a write) cancelled a wrong turn or missed the right one.
- "The session can tell which turn a log turn belongs to from a host turn it was told earlier." The writer names the owner with the write that opens the log turn. #5089 labeled the log turn at its open from the last watch; #5232 relabeled it at a later write. Both guessed.
- "A later turn whose writes match may continue a log turn that another turn left open." By F5, a mark then also ends the other turn's content, and a mark the other turn left ends the later turn. One log turn has one owner.
- "One flag says the open turn is cancelled, and one slot says which mark synced." A mark is a request for one named turn, and its ack names that turn.
- "Cancelled shows when the worker is done, when the end was sent to be saved, or when some mark synced." It shows when the turn can never resume, which the session knows.

## Ground-up design

There are three owners, and each one holds only its own state.

1. The worker owns the cancel requests, under its lock. A cancel names a turn id. One locked step either cancels that turn while it runs, or records the stop for that turn's take. No call cancels "whatever runs", except a close, a shutdown, or a session switch, which end every turn of the agent (`WorkerRuntime.stopTurn`, `cancelRunningTurn`, `cancelTurnOnScreen`, `cancelApprovalWait`; these are in place since #5232). When the cancel is to be kept, the same step asks the session for that turn's mark. It does not set a flag.
2. The session owns the log turns, under its lock. Each open log turn has one owner, which is set by the write that opens it and only when that write lands. A write for another turn closes the open log turn in the same batch, and then opens its own:
   - closed as superseded, which no launch resumes, marked or not. (The build closes a marked one this way too: the turn's own late commit, after its next turn began, writes it whole again, and a cancelled close would keep it twice.)

   A failed batch leaves the log as it was. A mark request names a turn, and costs no lock: one atomic store and one wake, safe from a signal handler. The marker writes a mark only into that turn's own log turn. A request for a turn whose log turn is not open yet goes into that turn's first write. A request for a turn whose log turn has closed already needs nothing, because its end is on disk. When a turn becomes final, the session reports it by id. A turn is final when its end is synced, its mark is synced, or its log turn was closed by another turn's open.
3. The screen owns the notices. A notice names its turn and its session. It says "Cancelled" once the session reports that turn final, and a session switch drops the old session's notices.

Resume: the next launch's first turn that continues an open log turn of the last run takes it over as its owner, as today. That log turn has no owner in this run.

`design-a.mmd` draws it; `design-b.mmd` draws the other design; `current.mmd` draws today's flow and where it breaks.

## The bugs, and the rule each one breaks

Each bug is a config of `../TurnCancel.tla` that must break the rule named beside it. The test column names the test that failed first in the bug's round (B1 to B11), or the test the build adds that fails on `79825aadd` (B12 to B14).

| Bug | Review | What went wrong | Rule broken (`current-*.cfg`) | Test |
| --- | --- | --- | --- | --- |
| B1 | #4562 | A parent's stop before the child's turn began set the worker's flag, which the take cleared. | NoSendAfterStop (`flag-cleared-at-begin`) | `managed_owner.zig` "a stop of a child's work that lands before its turn begins is kept for that turn, until the next work (D108)" |
| B2 | #4562 | "Cancelled" showed once the worker was done, before the end was saved. | ShownCancelKept (`cancelled-when-done`) | `app_worker_runtime.zig` "a cancel whose mark is not synced says Cancelled once the loop saved its turn's end (D108)"; `Resume.tla` `shows_cancelled_when_done` |
| B3 | #4562 | `/new` after Esc said "Cancelled" on the new session's screen. | NoticeOnItsScreen (`notice-survives-switch`) | `tests/tla/drivers/tui_close/cancel_mark.test.ts` "a /new after Esc never says Cancelled on the new session's screen, and the closed session keeps the cancel" |
| B4 | #4863 | A failed or dropped save of the end counted as saved. | ShownCancelKept (`failed-end-counts`) | `app_worker_runtime.zig` "a cancel whose turn's end failed to save never says Cancelled without its synced mark (D108)" |
| B5 | #4863 | A stop before the take reached the turn only after it began, so the turn could send first. | NoSendAfterStop (`retake-after-begin`) | `worker_runtime.zig` "a stop of a turn that has not begun stops that turn from its start, however it begins, and no other turn (R2.4, D108)" |
| B6 | #4922 | A count of turns begun made a stop cancel the running turn ahead of the work's. | StopReachesItsTurn (`counted-skips`) | `tool_host.zig` "the parent's stop of a running turn the user typed, while another prompt waits behind it, stops the running turn and not the waiting one (R2.4, D108)" |
| B7 | #4922 | A failed start left the count's latch armed, and the next turn began stopped. | StopOnlyItsTurn (`counted`) | `managed_owner.zig` "a stop of a hosted work whose start failed before its prompt was queued leaves the child's next turn alone (R2.4)" |
| B8 | #4922 | One synced flag: a later turn's mark said "Cancelled" for an earlier turn. | ShownCancelKept (`unlabeled-mark`) | `app_worker_runtime.zig` "a later turn's synced mark never says Cancelled for an earlier cancel whose end failed to save (D108)" |
| B9 | #5089 | The slot's wait cancelled whatever turn ran. | StopOnlyItsTurn (`untargeted-poll`) | `app_agents_runtime.zig` "a stopped run's wait leaves alone the question of a turn the run does not own (R2.4)" |
| B10 | #5089 | The stop read that its turn ran, let go of the lock, then cancelled the turn that ran by then. | StopOnlyItsTurn (`split-stop`) | `worker_runtime.zig` "a stop of a running turn cancels it and keeps its cancel in the same locked step, and reaches no later turn (R2.4, D108)" |
| B11 | #5089 | A later turn continued a log turn a failed commit left, and its mark named the turn before. | SyncedMarkNamesItsTurn (`stale-label`) | `session_adapter.zig` "a turn that continues the log turn a failed commit left open has its synced mark name it, not the turn before (D108)" |
| B12 | #5232 | A later turn continued a log turn that already carried a mark, so a crash dropped it, and its own mark never synced. | UncancelledResumes (`continue-marked`) | new: a later turn never continues a marked log turn, and resumes after a crash |
| B13 | #5232 | Turn 2's cancel before its first write marked turn 1's open log turn, and the screen heard turn 1. | SyncedMarkNamesItsTurn (`mark-before-own-write`) | new: a mark asked for a turn that has not written goes into its own first write, and turn 1's log turn stays unmarked |
| B14 | #5232 | The log turn took turn 2's name before turn 2's write landed, and turn 2's mark then marked turn 1's content. | SyncedMarkNamesItsTurn (`adopt-before-write`) | new: a write that fails leaves the open log turn's owner as it was |

Two more failures came from CI, not from a review. #5232's first version dropped the worker's `cancel requested processing=` trace line, which four E2E tests wait for. The full-disk grid row on macOS (`sessions.test.ts`, "a session crashed-mid-tool, entered by app") is open question Q1.

## Two designs, scored

| | Design a: owned log turns | Design b: hand-over (#5232 with its review's guards) |
| --- | --- | --- |
| Rules held in the model | all 10 (`design-a.cfg`, 4.1 million states, depth 26) | breaks MarkOnlyCancelled (`design-b.cfg`): turn 2 takes over turn 1's failed log turn, and turn 2's stop then ends turn 1 too |
| Bugs caught as old behaviors | 14 of 14 | the #5232 three need three new guards |
| New state | per log turn, its owner; a mark request is a turn id | per log turn, its owner; a hand-over step; three guards |
| What it drops | the flag pointer (`watchCancel`), `watched_host_turn`, `open_host_turn`, `adoptOpenTurnLocked`, the worker's `cancel_intent` flag | nothing |
| Cost | about 1,200 lines with tests, in `session_adapter.zig`, `worker_runtime.zig`, the hosts' wiring, the screen | about 300 lines, but the merged turn stays wrong by F5 |
| RULES.md | R1.8 one owner for each state; R2.4 the named turn only | R2.4 broken by F5 |

## Gap from today, and the pick

Pick design a. It is the only design that holds every fact. It is also simpler: it drops the label and the guessing, and adds no guard.

| Part | Today (`79825aadd`) | Keep or change |
| --- | --- | --- |
| Turn ids named before the queue | `App.snapshotPrompt`, `hostedPromptNamed` | keep |
| Stops by turn id, in one locked step | `WorkerRuntime.stopTurn`, `cancelRunningTurn`, `cancelTurnOnScreen`, `cancelApprovalWait` (`worker_runtime.zig:1506-1569`) | keep |
| The take reads only its own stop | `beginPromptTurnCancelsLocked` (`worker_runtime.zig:1617`) | keep |
| The kept cancel | a bool, `cancel_intent` (`worker_runtime.zig:1069`), which the session reads through a pointer (`session_adapter.zig:2360`, `watchCancel` `:3651`) | change: a mark request for the turn id, `Session.requestMark(id)` |
| Which turn a log turn belongs to | the last watch at open (`watched_host_turn` `:2369`, `open_host_turn` `:2372`), changed at a later write (`adoptOpenTurnLocked` `:4750`) | change: set only by the write that opens it, `Session.beginTurn(id)` before that write |
| A later turn and a log turn another turn left open | continued when its writes match (`streamedPrefix` `:4726`) | change: the later turn's first write closes it, as cancelled when marked, else as superseded, in the same batch as its own open |
| The marker | marks the open log turn when the flag is set (`markCancelled` `:3681`, `cancelNeedsMarkLocked` `:3704`) | change: marks only the log turn of a turn it was asked for |
| The ack | the open log turn's label (`writeCancelMarkHeld` `:3734`, `cancel_mark_synced` `worker_runtime.zig:1074`) | change: the turn that became final, by id |
| The screen | "Cancelled" when the mark synced for that id or the end saved (`finishCancelNotice`, `app_worker_runtime.zig:1228`) | change: when the session reports the turn final |
| `fx ask`, ACP, a plain subagent run | a bool flag each (`cli_ask.zig:1246`, `acp/sessions.zig:1573`, `agent_adapter.zig:707`) | change: `beginTurn(id)` and `requestMark(id)` through the same session API, and the session sink for ACP |
| The untargeted cancel calls | test callers only (`requestTurnCancel`, `requestInteractiveCancel`, `cancelApprovalTurn`) | change: close, shutdown and switch keep one named call each; the tests move to the named calls |

## Open questions

- Q1, for Pranit: on a full disk, a crashed turn's continuation that cannot write leaves an open log turn. Under design a, the person's next prompt closes it as superseded, and that prompt's own log turn still carries the continuation (`turn_continued`), so no work is lost. Today the prompt merges into that log turn instead. The macOS grid row in `sessions.test.ts` checks that no log ever holds `superseded`, so design a needs that row to accept one superseded failed continuation on a full disk. Is that the behavior you want?
- Q2: should a turn that only another turn's open closed, as superseded, show "Cancelled"? Design a says yes, because it can never resume (F7). Today it says "Cancelling…" until the next launch.
