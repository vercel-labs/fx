# Plan: build design a

Specs: `README.md`, `TECHNICAL.md`. Design: `DESIGN.md`. Model: `../TurnCancel.tla` with `../design-a.cfg`. Chart: `design-a.mmd`. Code cited is `origin/main` at `79825aadd`.

## The design in one paragraph

The worker owns cancel requests by turn id, in one locked step, and a kept cancel asks the session for that turn's mark. The session owns log turns: the write that opens a log turn names its one owner, and only when it lands; another turn's write closes it (cancelled when marked, else superseded) in the same batch as its own open, and never continues it. The marker writes a mark only into the asked turn's own log turn, or into that turn's first write. The session reports a turn final, by id, once its end, its mark, or its close is synced. The screen says "Cancelled" for a notice's turn only when that turn's session reports it final, and drops the old session's notices at a switch.

## Score

| | Design a | Design b |
| --- | --- | --- |
| Rules held (`check.sh`) | all 10, 4.1 million states | breaks `MarkOnlyCancelled` |
| Old bugs as counterexamples | 14 of 14 | needs three more guards |
| State it adds | owner per log turn, a set of mark requests, a set of final turns | owner per log turn, hand-over, three guards |
| State it drops | `watchCancel` pointer, `watched_host_turn`, `open_host_turn`, `adoptOpenTurnLocked`, worker `cancel_intent`, `cancel_mark_synced` | none |

## Places to change

| Place | Today | Change |
| --- | --- | --- |
| `src/core/session/session_adapter.zig:2360-2375` | `cancel_intent`, `cancel_synced`, `watched_host_turn`, `open_host_turn` | an owner for the open log turn, a small lock-free set of mark requests, a small lock-free set of final turns |
| `session_adapter.zig:3651`, `:3671` | `watchCancel`, `watchCancelSynced` | `beginTurn(id)`, `requestMark(id)`, `turnFinal(id)` |
| `session_adapter.zig:3681`, `:3704`, `:3734` | `markCancelled`, `cancelNeedsMarkLocked`, `writeCancelMarkHeld` mark the open log turn when the flag is set | mark only the open log turn whose owner has a request; record that owner final once synced |
| `session_adapter.zig:3078` | `commitTurnLocked` | record the owner final once its end is synced |
| `session_adapter.zig:4538`, `:4726`, `:4750` | `startedTurn`, `streamedPrefix`, `adoptOpenTurnLocked` let a later turn continue or take over another's log turn | the first write of another owner closes the open log turn and opens its own in one batch; `streamedPrefix` serves only the same owner and a resume's takeover (owner 0); delete `adoptOpenTurnLocked` |
| `session_adapter.zig:3753` | `markClosing` | marks each open log turn whose owner has a request; unchanged for the rest |
| `src/core/session/session_sink.zig:565` | `watchCancel` | `beginTurn`, `requestMark`, `turnFinal` |
| `src/core/agent/worker_runtime.zig:1069`, `:1074` | `cancel_intent`, `cancel_mark_synced` | removed; the kept-cancel branch of `stopTurn` (`:1569`), `cancelRunningTurn` (`:1506`), `cancelTurnOnScreen` (`:1542`), `cancelApprovalWait` (`:1555`), and `beginPromptTurnCancelsLocked` (`:1617`) calls `requestMark(id)` in its locked step; keep the `cancel requested processing=` trace line |
| `worker_runtime.zig:1403`, `:1451`, `:1479` | `requestTurnCancel`, `requestInteractiveCancel`, `cancelApprovalTurn`, test callers only | removed; their tests move to the named calls |
| `src/core/agent/runtime/deps.zig:382`, `request_recovery.zig:377` | `cancel_intent` bool pointer | a query of the running turn's own kept cancel |
| `src/core/app/app_agent_runtime.zig:1677` | `watchPersonCancel` | `beginTurn(turn_id)` |
| `src/core/app/app_worker_runtime.zig:1228` | `finishCancelNotice` reads `cancel_mark_synced` and the saved end | the notice keeps `{turn, session}` and settles on `turnFinal(turn)`; a switch drops old notices |
| `src/core/cli/cli_ask.zig:1246`, `:3120` | `watchCancel(flag)`; Ctrl+C sets the flag | `beginTurn(id)`; Ctrl+C calls `requestMark(id)` |
| `src/acp/sessions.zig:1573`, `src/acp/server.zig:323` | `sink.watchCancel(&cancel_intent)` | `sink.beginTurn(id)`; `session/cancel` calls `sink.requestMark(id)` |
| `src/core/subagent/agent_adapter.zig:707`, `:719` | `watchChildCancel`, `child.watchCancel(flag)` | `beginTurn(id)` and `requestMark(id)` |
| `tests/tla/subagent/TurnStop.tla:429` | the invariant `MatchingTurnContinues` requires a later turn to continue another's log turn (`turn-stop.cfg`, `turn-stop-simulate.cfg`, `turn-stop-mutation-supersede-earlier-host.cfg`) | drop the invariant, the continuation it checks, and that mutation config; `TurnCancel.tla` owns log turns |
| `.github/workflows/ci.yml`, `scripts/detect-ci-need.sh` | no `turn_cancel` job | run `tests/tla/turn_cancel/check.sh` with the subagent and session-write models |

## Edge cases

The table in `TECHNICAL.md` is the list. Each row maps to a bug test below or to a model rule.

## Tests, one per bug, each failing first on `79825aadd`

B1 to B11 have tests that failed first in their own round; the build keeps them and runs each against the new code. B11's test changes, because a later turn no longer continues the log turn. B12 to B14 are new, from the #5232 review's repros, and fail on `79825aadd`.

| Bug | Test (file: name) |
| --- | --- |
| B1 | `managed_owner.zig`: "a stop of a child's work that lands before its turn begins is kept for that turn, until the next work (D108)" |
| B2 | `app_worker_runtime.zig`: "a cancel whose mark is not synced says Cancelled once the loop saved its turn's end (D108)"; `Resume.tla` `shows_cancelled_when_done` |
| B3 | `tests/tla/drivers/tui_close/cancel_mark.test.ts`: "a /new after Esc never says Cancelled on the new session's screen, and the closed session keeps the cancel" |
| B4 | `app_worker_runtime.zig`: "a cancel whose turn's end failed to save never says Cancelled without its synced mark (D108)" |
| B5 | `worker_runtime.zig`: "a stop of a turn that has not begun stops that turn from its start, however it begins, and no other turn (R2.4, D108)" |
| B6 | `tool_host.zig`: "the parent's stop of a running turn the user typed, while another prompt waits behind it, stops the running turn and not the waiting one (R2.4, D108)" |
| B7 | `managed_owner.zig`: "a stop of a hosted work whose start failed before its prompt was queued leaves the child's next turn alone (R2.4)" |
| B8 | `app_worker_runtime.zig`: "a later turn's synced mark never says Cancelled for an earlier cancel whose end failed to save (D108)" |
| B9 | `app_agents_runtime.zig`: "a stopped run's wait leaves alone the question of a turn the run does not own (R2.4)" |
| B10 | `worker_runtime.zig`: "a stop of a running turn cancels it and keeps its cancel in the same locked step, and reaches no later turn (R2.4, D108)" |
| B11 | `session_adapter.zig`, renamed: "a turn that writes after a failed commit left a log turn open closes it as superseded, and its synced mark names only itself (D108)" |
| B12 | `session_adapter.zig`, new: "a turn that writes after a marked log turn closes it as cancelled and never continues it, and resumes after a crash (D108)" |
| B13 | `session_adapter.zig`, new: "a mark asked for a turn before its first write goes into that write, and the open log turn of the turn before stays unmarked (D108)" |
| B14 | `session_adapter.zig`, new: "a write that fails leaves the open log turn and its owner as they were (D108)" |

From the #5232 review's follow-ups, also add: `worker_runtime.zig` "an approval wait's cancel names the shown turn" for `cancelApprovalWait`, and "a ninth stop before the take never drops a stop that a take still reads" for `stopped_turns`.

## Build order

1. Write B11 (renamed) to B14 and the two follow-up tests; run each with `zig build test -Dtest-filter=<file>.test` and see it fail on `79825aadd`.
2. Session: the owned log turn, `beginTurn`, `requestMark`, `turnFinal`; drop the label and the takeover.
3. Worker and deps: `requestMark` in each locked step; drop the bool, the synced slot, and the untargeted calls.
4. Hosts: app, `fx ask`, ACP through the sink, plain subagent run.
5. Screen: notices by `{turn, session}` and `turnFinal`.
6. `TurnStop.tla` without `MatchingTurnContinues`; run `tests/tla/turn_cancel/check.sh` in the job that runs `tests/tla/subagent/check.sh` (`ci.yml:1503`).
7. Run every test in the table, `tests/tla/turn_cancel/check.sh`, `tests/tla/recovery/check.sh`, `tests/tla/subagent/check.sh`, the E2E files in `TECHNICAL.md`, and drive `./zig-out/bin/fx`: Esc, "Cancelled", `kill -9`, `fx -c`.

## Open questions

Q1 and Q2 in `DESIGN.md` must have answers before step 2.

## As built

Branch `fazxes/turn-cancel-owned-turns`. Names differ from the plan: `beginTurn(id)` is `Session.turnBegins(id)` (`Session.beginTurn` already opens a turn on disk), `requestMark` and `turnFinal` are `TurnMarks.request` and `TurnMarks.isFinal` on a record the host owns per agent (`src/core/session/turn_marks.zig`), because the worker outlives the sessions it writes. Found while building, and added to the model:

- A turn's commit can land after the next turn began (the commit gate's limit, and hosts with no gate), so the app's commit names its turn (`Session.commitTurnOf`, `prepareTurnOf`).
- That late commit closes the next turn's log turn; the next turn's next write opens a new one, and is not final any more unless it carries the mark (`TurnMarks.clearFinal`; `current-final-kept-at-reopen.cfg` breaks `CancelledNeverResumes` without it).
- A store that a failed write poisoned (D40) takes no more lines, so another turn's log turn is not closed there.
- The stops of turns that have not begun grow on demand instead of dropping the oldest past eight.

Left for a follow-up: removing `requestTurnCancel`, `requestInteractiveCancel`, and `cancelApprovalTurn`. No production code calls them, but about 30 worker tests do, many with no active turn id, and each needs its own review.
