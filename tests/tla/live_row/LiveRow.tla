------------------------------ MODULE LiveRow --------------------------------
(***************************************************************************)
(* Target design for the two-row live and finished turn-status model.      *)
(* Status: not yet landed in src/. The single-turn provider-stream phase   *)
(* wording remains modeled by tests/tla/activity_row/ActivityRow.tla.      *)
(*                                                                         *)
(* Model overview:                                                         *)
(*   - Live row: at most one ephemeral row per agent, owned by the         *)
(*     activity band directly above the input box (`PaintPlan.activity_band`*)
(*     via `render_input.buildLiveRow` and `shimmer_runtime.paintLiveRow`).*)
(*     It never lives in the chat transcript, never appears above a newer  *)
(*     notice, and is erased before any scroll without adding ESC[3J].     *)
(*   - Finished row: each completed turn with a summary emits one          *)
(*     permanent `.turn_summary` row into chat (`appendTurnSummaryEntry`   *)
(*     with snapshotted recap). If the agent has active own waits          *)
(*     (subagents or monitors) when the pacer drains, the summary is held  *)
(*     in `TranscriptSlot` (`PendingTurnSummary`, isolated per agent) and  *)
(*     a hidden turn-end mark closes the turn in transcript projections.   *)
(*   - Flush triggers:                                                     *)
(*       1. Last wait ends (`reconcilePendingTurnSummaries` in the main    *)
(*          loop, including hidden parents whose child uses                *)
(*          `report: "never"` via `visitScreen`, skipped while a session   *)
(*          scrollback handoff is pending).                                *)
(*       2. Next turn starts (interactive submit and all `begin_*` arms,   *)
(*          including a `report: "final"` wake before the next turn).      *)
(*       3. Clean exit (`/quit`, SIGTERM, SIGINT, SIGHUP) when neither a   *)
(*          non-Ctrl+O alternate screen nor a terminal reset blocks paint. *)
(*       4. Session clear/new/reset with `preserve_scrollback` (whereas    *)
(*          an unconditional `clearTranscript` drops it).                  *)
(*   - Crash/resume and `--upgrade-relaunch`: `turn_end.turn_summary` is   *)
(*     already persisted when the turn finishes draining. If `main` runs   *)
(*     monitors, this is not `/fork`, and a saved monitor file exists,     *)
(*     `ResumeProjection.install` transfers `PendingTurnSummary` and holds *)
(*     it for one post-first-frame tick with no live-row flash until       *)
(*     `followOpenSession` finishes and clears `awaiting_monitor_restore`  *)
(*     via `defer` on every exit path (even when zero monitors restore).   *)
(*   - One-place-only count: when `on_screen` displays `waiting_on`, the   *)
(*     bottom-right hint subtracts `waits[on_screen]` with saturation so   *)
(*     counts are never duplicated while other instances' subagents stay   *)
(*     visible. When the live row is active or suppressed (modal, pending  *)
(*     card, narrow/short terminal, Ctrl+Z), the bottom right keeps all.   *)
(*                                                                         *)
(* Nine state variables, thirteen actions, nine safety invariants, one     *)
(* liveness property (`EventuallyFlushed`), and seven planted mutants.     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Agents,    \* {"main", "sub"}
  MaxTurns,  \* 2
  MaxWaits,  \* 2
  Mutant     \* "none" or one of the 7 planted defect names

Mutants == {
  "none",
  "drop_resume_transfer",  \* ResumeProjection.install drops pending summary
  "double_write",          \* flush writes without clearing pending once
  "drop_hidden_never",     \* reconcile checks only on_screen, skips hidden agent
  "skip_begin_flush",      \* starting a turn skips flushing prior pending summary
  "leak_live_row",         \* waiting_on stays shown while a turn is active (2 rows)
  "stuck_await_mon",       \* FinishRestore misses defer when 0 monitors restore
  "dup_footer"             \* bottom-right count fails to subtract shown waits
}

ASSUME Agents = {"main", "sub"}
ASSUME MaxTurns \in 1..4
ASSUME MaxWaits \in 1..4
ASSUME Mutant \in Mutants

Turns == 1..MaxTurns
PendingStates == {"none", "held", "await_mon", "await_mon_empty"}
Phases == {"idle", "streaming", "pacer"}
TurnStates == {"new", "run", "held", "written", "cancel", "cleared"}
MonKinds == {"none", "empty", "active"}

FlagSpace == [
  out_of_order: BOOLEAN,     \* TRUE if a turn started with prior pending unflushed
  live_suppressed: BOOLEAN,  \* modal, pending card, rows <= 6, Ctrl+Z, or alt/reset
  handoff: BOOLEAN,          \* pending_session_scrollback_handoff blocks reconcile
  exited: BOOLEAN,           \* TRUE after CleanExit until resumed
  resumed: BOOLEAN           \* bounds CrashResume to one crash/reopen per trace
]

VARIABLES
  on_screen,  \* Agents: agent whose transcript owns the terminal screen
  phase,      \* [Agents -> Phases]: per-agent streaming/pacer/idle state
  pending,    \* [Agents -> PendingStates]: PendingTurnSummary hold state
  pending_t,  \* [Agents -> 0..MaxTurns]: turn ID held in pending[a] (0 if none)
  waits,      \* [Agents -> 0..MaxWaits]: active own subagent + monitor waits
  t_owner,    \* [Turns -> Agents \cup {"none"}]: owning agent of turn t
  t_state,    \* [Turns -> TurnStates]: lifecycle state ("held"/"written" => persisted)
  t_writes,   \* [Turns -> 0..2]: count of chat writes of turn t's finished row
  flags       \* FlagSpace: screen/handoff/exit/order record

vars == <<on_screen, phase, pending, pending_t, waits, t_owner, t_state, t_writes, flags>>

(* ------------------------------ Helpers --------------------------------- *)

Min2(x) == IF x <= 2 THEN x ELSE 2
SatSub(x, y) == IF x >= y THEN x - y ELSE 0
IsPending(s) == s # "none"
IsAwaitMon(s) == s \in {"await_mon", "await_mon_empty"}

HasFreshTurn == \E t \in Turns : t_state[t] = "new"
FreshTurn == CHOOSE t \in Turns : t_state[t] = "new"

HasRunningTurn(a) == \E t \in Turns : t_owner[t] = a /\ t_state[t] = "run"
RunningTurn(a) == CHOOSE t \in Turns : t_owner[t] = a /\ t_state[t] = "run"

\* Under Mutant = "double_write", the first flush writes without clearing pending.
ClearsOnFlush(t) == ~(Mutant = "double_write" /\ t_writes[t] = 0)

PhaseActive(a) == ~flags.exited /\ ~flags.live_suppressed /\ phase[a] # "idle"

ShowWaiting(a) ==
  /\ ~flags.exited
  /\ waits[a] > 0
  /\ ~flags.live_suppressed
  /\ (Mutant = "leak_live_row" \/ phase[a] = "idle")

LiveRowCount(a) ==
  (IF PhaseActive(a) THEN 1 ELSE 0) + (IF ShowWaiting(a) THEN 1 ELSE 0)

LiveRowKind(a) ==
  IF PhaseActive(a) THEN "active"
  ELSE IF ShowWaiting(a) THEN "waiting_on"
  ELSE "none"

\* The live row occupies only the activity band above the input box, never chat.
LiveRowSlot(a) == IF LiveRowCount(a) = 0 THEN "none" ELSE "above_input"

\* Bottom-right indicator count given total waits (own + other instances).
FooterWaitCount(a, total) ==
  IF Mutant = "dup_footer" THEN total
  ELSE IF LiveRowKind(a) = "waiting_on" THEN SatSub(total, waits[a])
  ELSE total

\* Shared helper for starting a turn on agent a, flushing any held summary first.
BeginTurnFor(a) ==
  LET nt == FreshTurn
      had == IsPending(pending[a])
      ot == pending_t[a]
  IN /\ phase' = [phase EXCEPT ![a] = "streaming"]
     /\ t_owner' = [t_owner EXCEPT ![nt] = a]
     /\ IF had /\ Mutant = "skip_begin_flush"
        THEN /\ t_state' = [t_state EXCEPT ![nt] = "run"]
             /\ flags' = [flags EXCEPT !.out_of_order = TRUE]
             /\ UNCHANGED <<pending, pending_t, t_writes>>
        ELSE IF had
        THEN /\ t_state' = [t_state EXCEPT ![ot] = "written", ![nt] = "run"]
             /\ t_writes' = [t_writes EXCEPT ![ot] = Min2(@ + 1)]
             /\ IF ClearsOnFlush(ot)
                THEN /\ pending' = [pending EXCEPT ![a] = "none"]
                     /\ pending_t' = [pending_t EXCEPT ![a] = 0]
                ELSE UNCHANGED <<pending, pending_t>>
             /\ UNCHANGED flags
        ELSE /\ t_state' = [t_state EXCEPT ![nt] = "run"]
             /\ UNCHANGED <<pending, pending_t, t_writes, flags>>

\* Shared helper for flushing agent a's pending summary into chat.
FlushPending(a) ==
  LET t == pending_t[a]
  IN /\ t_state' = [t_state EXCEPT ![t] = "written"]
     /\ t_writes' = [t_writes EXCEPT ![t] = Min2(@ + 1)]
     /\ IF ClearsOnFlush(t)
        THEN /\ pending' = [pending EXCEPT ![a] = "none"]
             /\ pending_t' = [pending_t EXCEPT ![a] = 0]
        ELSE UNCHANGED <<pending, pending_t>>

(* ------------------------------ Init ------------------------------------ *)

Init ==
  /\ on_screen = "main"
  /\ phase = [a \in Agents |-> "idle"]
  /\ pending = [a \in Agents |-> "none"]
  /\ pending_t = [a \in Agents |-> 0]
  /\ waits = [a \in Agents |-> 0]
  /\ t_owner = [t \in Turns |-> "none"]
  /\ t_state = [t \in Turns |-> "new"]
  /\ t_writes = [t \in Turns |-> 0]
  /\ flags = [out_of_order |-> FALSE, live_suppressed |-> FALSE,
              handoff |-> FALSE, exited |-> FALSE, resumed |-> FALSE]

(* ------------------------------ Actions (13) ---------------------------- *)

\* 1. Interactive submit or any `begin_*` arm starts a turn on an idle agent.
StartTurn(a) ==
  /\ ~flags.exited
  /\ phase[a] = "idle"
  /\ HasFreshTurn
  /\ BeginTurnFor(a)
  /\ UNCHANGED <<on_screen, waits>>

\* 2. Model stream completes. With has_sum = TRUE, `turn_end.turn_summary` is
\*    persisted and the assistant pacer finishes draining before presentation.
\*    With has_sum = FALSE (Esc cancel or summary-less turn), no summary is held.
FinishDrain(a, has_sum) ==
  /\ ~flags.exited
  /\ phase[a] = "streaming"
  /\ HasRunningTurn(a)
  /\ LET t == RunningTurn(a)
     IN IF has_sum
        THEN /\ phase' = [phase EXCEPT ![a] = "pacer"]
             /\ t_state' = [t_state EXCEPT ![t] = "held"]
             /\ pending' = [pending EXCEPT ![a] = "held"]
             /\ pending_t' = [pending_t EXCEPT ![a] = t]
        ELSE /\ phase' = [phase EXCEPT ![a] = "idle"]
             /\ t_state' = [t_state EXCEPT ![t] = "cancel"]
             /\ UNCHANGED <<pending, pending_t>>
  /\ UNCHANGED <<on_screen, waits, t_owner, t_writes, flags>>

\* 3. Assistant pacer finishes draining (`finishPromptPresentation`). If no wait
\*    and no scrollback handoff is active, the finished row swaps in atomically.
PacerDone(a) ==
  /\ ~flags.exited
  /\ phase[a] = "pacer"
  /\ phase' = [phase EXCEPT ![a] = "idle"]
  /\ IF pending[a] = "held" /\ waits[a] = 0 /\ ~flags.handoff
     THEN FlushPending(a)
     ELSE UNCHANGED <<pending, pending_t, t_state, t_writes>>
  /\ UNCHANGED <<on_screen, waits, t_owner, flags>>

\* 4. An active turn spawns a background subagent or monitor.
SpawnWait(a) ==
  /\ ~flags.exited
  /\ phase[a] = "streaming"
  /\ waits[a] < MaxWaits
  /\ waits' = [waits EXCEPT ![a] = @ + 1]
  /\ UNCHANGED <<on_screen, phase, pending, pending_t, t_owner, t_state, t_writes, flags>>

\* 5. A subagent or monitor wait ends.
\*    wake = FALSE: silent end (`report: "never"` or monitor stop).
\*    wake = TRUE:  `report: "final"` wake starting the next turn immediately.
EndWait(a, wake) ==
  /\ ~flags.exited
  /\ waits[a] > 0
  /\ waits' = [waits EXCEPT ![a] = @ - 1]
  /\ IF wake
     THEN /\ phase[a] = "idle"
          /\ HasFreshTurn
          /\ BeginTurnFor(a)
          /\ UNCHANGED on_screen
     ELSE UNCHANGED <<on_screen, phase, pending, pending_t, t_owner, t_state, t_writes, flags>>

\* 6. Main-loop reconciliation (`reconcilePendingTurnSummaries`). Covers hidden
\*    agents (`visitScreen`) and is skipped while a scrollback handoff is open.
Reconcile(a) ==
  /\ ~flags.exited
  /\ ~flags.handoff
  /\ phase[a] = "idle"
  /\ pending[a] = "held"
  /\ waits[a] = 0
  /\ (Mutant # "drop_hidden_never" \/ a = on_screen)
  /\ FlushPending(a)
  /\ UNCHANGED <<on_screen, phase, waits, t_owner, flags>>

\* 7. Switch the agent displayed on screen without disturbing either slot.
Switch(a) ==
  /\ ~flags.exited
  /\ a # on_screen
  /\ on_screen' = a
  /\ UNCHANGED <<phase, pending, pending_t, waits, t_owner, t_state, t_writes, flags>>

\* 8. Session clear/new/reset on the displayed idle agent.
\*    preserve = TRUE: flush held summary and open scrollback handoff.
\*    preserve = FALSE: unconditional clear drops any held summary.
Clear(a, preserve) ==
  /\ ~flags.exited
  /\ ~flags.handoff
  /\ a = on_screen
  /\ phase[a] = "idle"
  /\ (preserve \/ IsPending(pending[a]))
  /\ IF preserve
     THEN /\ IF IsPending(pending[a])
             THEN FlushPending(a)
             ELSE UNCHANGED <<pending, pending_t, t_state, t_writes>>
          /\ flags' = [flags EXCEPT !.handoff = TRUE]
     ELSE /\ LET t == pending_t[a]
             IN /\ t_state' = [t_state EXCEPT ![t] = "cleared"]
                /\ pending' = [pending EXCEPT ![a] = "none"]
                /\ pending_t' = [pending_t EXCEPT ![a] = 0]
                /\ UNCHANGED <<t_writes, flags>>
  /\ UNCHANGED <<on_screen, phase, waits, t_owner>>

\* 9. Scrollback handoff completes (`settlePendingLiveSessionTransition`).
FinishHandoff ==
  /\ ~flags.exited
  /\ flags.handoff
  /\ flags' = [flags EXCEPT !.handoff = FALSE]
  /\ UNCHANGED <<on_screen, phase, pending, pending_t, waits, t_owner, t_state, t_writes>>

\* 10. Process crash (SIGKILL) or reopen followed by `/resume`,
\*     `--upgrade-relaunch`, or `/fork` (`mon_kind = "none"`).
\*     Subagents do not survive; `main`'s already-persisted held summary is
\*     either written immediately (`"none"`) or held for one post-first-frame
\*     tick (`"empty"` for a saved file with 0 restorable monitors, `"active"`
\*     when at least one monitor will restart).
CrashResume(mon_kind) ==
  /\ ~flags.resumed
  /\ mon_kind \in MonKinds
  /\ LET had == IsPending(pending["main"])
         lt == pending_t["main"]
         \* Avoid redundant mon_kind branching when no summary is held.
     IN /\ (~had => mon_kind = "none")
        \* Skip no-op resume from an already-clean idle initial/resumed state.
        /\ (had \/ flags.exited \/ flags.handoff \/ flags.live_suppressed
            \/ on_screen # "main"
            \/ \E a \in Agents : phase[a] # "idle" \/ waits[a] > 0 \/ IsPending(pending[a]))
        /\ on_screen' = "main"
        /\ phase' = [a \in Agents |-> "idle"]
        /\ waits' = [a \in Agents |-> 0]
        /\ flags' = [flags EXCEPT !.live_suppressed = FALSE,
                                  !.handoff = FALSE,
                                  !.exited = FALSE,
                                  !.resumed = TRUE]
        /\ IF had /\ mon_kind = "none"
           THEN /\ pending' = [a \in Agents |-> "none"]
                /\ pending_t' = [a \in Agents |-> 0]
                /\ t_state' = [t \in Turns |->
                     IF t = lt THEN "written"
                     ELSE IF t_state[t] = "run" THEN "cancel"
                     ELSE IF t_owner[t] = "sub" /\ t_state[t] = "held" THEN "cleared"
                     ELSE t_state[t]]
                /\ t_writes' = [t_writes EXCEPT ![lt] = Min2(@ + 1)]
           ELSE IF had
           THEN /\ IF Mutant = "drop_resume_transfer"
                   THEN /\ pending' = [a \in Agents |-> "none"]
                        /\ pending_t' = [a \in Agents |-> 0]
                   ELSE /\ pending' = [a \in Agents |->
                             IF a = "main"
                             THEN (IF mon_kind = "active" THEN "await_mon" ELSE "await_mon_empty")
                             ELSE "none"]
                        /\ pending_t' = [a \in Agents |-> IF a = "main" THEN lt ELSE 0]
                /\ t_state' = [t \in Turns |->
                     IF t = lt THEN "held"
                     ELSE IF t_state[t] = "run" THEN "cancel"
                     ELSE IF t_owner[t] = "sub" /\ t_state[t] = "held" THEN "cleared"
                     ELSE t_state[t]]
                /\ UNCHANGED t_writes
           ELSE /\ pending' = [a \in Agents |-> "none"]
                /\ pending_t' = [a \in Agents |-> 0]
                /\ t_state' = [t \in Turns |->
                     IF t_state[t] = "run" THEN "cancel"
                     ELSE IF t_owner[t] = "sub" /\ t_state[t] = "held" THEN "cleared"
                     ELSE t_state[t]]
                /\ UNCHANGED t_writes
        /\ UNCHANGED t_owner

\* 11. Post-first-frame monitor restore (`followOpenSession`).
\*     Always clears `await_mon` to `"held"` via `defer` so a stale/empty saved
\*     monitor file never traps the final turn's summary.
FinishRestore ==
  /\ ~flags.exited
  /\ IsAwaitMon(pending["main"])
  /\ IF pending["main"] = "await_mon"
     THEN /\ \E n \in 1..MaxWaits : waits' = [waits EXCEPT !["main"] = n]
          /\ pending' = [pending EXCEPT !["main"] = "held"]
     ELSE /\ UNCHANGED waits
          /\ IF Mutant = "stuck_await_mon"
             THEN UNCHANGED pending
             ELSE pending' = [pending EXCEPT !["main"] = "held"]
  /\ UNCHANGED <<on_screen, phase, pending_t, t_owner, t_state, t_writes, flags>>

\* 12. Toggle live-row suppression (modal, pending card, short terminal, Ctrl+Z,
\*     non-Ctrl+O alternate screen, or pending terminal reset). Keeps pending held.
ToggleSuppress ==
  /\ ~flags.exited
  /\ flags' = [flags EXCEPT !.live_suppressed = ~@]
  /\ UNCHANGED <<on_screen, phase, pending, pending_t, waits, t_owner, t_state, t_writes>>

\* 13. Clean exit (`/quit`, SIGTERM, SIGINT, SIGHUP). Flushes the displayed
\*     agent's pending summary only when paint is not blocked by suppression
\*     (alternate screen or pending terminal reset), and hides the live row.
CleanExit ==
  /\ ~flags.exited
  /\ flags' = [flags EXCEPT !.exited = TRUE, !.handoff = FALSE]
  /\ phase' = [a \in Agents |-> "idle"]
  /\ waits' = [a \in Agents |-> 0]
  /\ IF ~flags.live_suppressed /\ IsPending(pending[on_screen])
     THEN LET ot == pending_t[on_screen]
          IN /\ t_state' = [t \in Turns |->
                  IF t = ot THEN "written"
                  ELSE IF t_state[t] = "run" THEN "cancel"
                  ELSE t_state[t]]
             /\ t_writes' = [t_writes EXCEPT ![ot] = Min2(@ + 1)]
             /\ IF ClearsOnFlush(ot)
                THEN /\ pending' = [pending EXCEPT ![on_screen] = "none"]
                     /\ pending_t' = [pending_t EXCEPT ![on_screen] = 0]
                ELSE UNCHANGED <<pending, pending_t>>
     ELSE /\ t_state' = [t \in Turns |-> IF t_state[t] = "run" THEN "cancel" ELSE t_state[t]]
          /\ UNCHANGED <<pending, pending_t, t_writes>>
  /\ UNCHANGED <<on_screen, t_owner>>

(* ------------------------------ Spec ------------------------------------ *)

Next ==
  \/ \E a \in Agents : StartTurn(a)
  \/ \E a \in Agents, has_sum \in BOOLEAN : FinishDrain(a, has_sum)
  \/ \E a \in Agents : PacerDone(a)
  \/ \E a \in Agents : SpawnWait(a)
  \/ \E a \in Agents, wake \in BOOLEAN : EndWait(a, wake)
  \/ \E a \in Agents : Reconcile(a)
  \/ \E a \in Agents : Switch(a)
  \/ \E a \in Agents, preserve \in BOOLEAN : Clear(a, preserve)
  \/ FinishHandoff
  \/ \E mon_kind \in MonKinds : CrashResume(mon_kind)
  \/ FinishRestore
  \/ ToggleSuppress
  \/ CleanExit

Fairness ==
  /\ \A a \in Agents : WF_vars(PacerDone(a))
  /\ \A a \in Agents : SF_vars(Reconcile(a))
  /\ WF_vars(FinishRestore)
  /\ SF_vars(FinishHandoff)

Spec == Init /\ [][Next]_vars /\ Fairness

(* ------------------------------ Invariants (9) -------------------------- *)

\* 1. Every state variable stays inside its finite domain.
TypeOK ==
  /\ on_screen \in Agents
  /\ phase \in [Agents -> Phases]
  /\ pending \in [Agents -> PendingStates]
  /\ pending_t \in [Agents -> 0..MaxTurns]
  /\ waits \in [Agents -> 0..MaxWaits]
  /\ t_owner \in [Turns -> Agents \cup {"none"}]
  /\ t_state \in [Turns -> TurnStates]
  /\ t_writes \in [Turns -> 0..2]
  /\ flags \in FlagSpace

\* 2. At most one live row exists for any agent (including on_screen).
AtMostOneLiveRow ==
  \A a \in Agents : LiveRowCount(a) <= 1

\* 3. A live row is shown only while active or idle-waiting (and unsuppressed),
\*    never after exit and never during a post-resume monitor-restore wait alone.
LiveRowOnlyWhenActiveOrWaiting ==
  \A a \in Agents :
    LiveRowKind(a) # "none" <=>
      (~flags.exited /\ ~flags.live_suppressed /\ (phase[a] # "idle" \/ waits[a] > 0))

\* 4. The live row occupies only the band above the input box (never chat),
\*    and only finalized `written` turns ever produce a chat summary row.
LiveRowNeverInChat ==
  /\ \A a \in Agents : LiveRowSlot(a) # "chat"
  /\ \A t \in Turns : t_writes[t] > 0 => t_state[t] = "written"

\* 5. Each turn's finished row is written into chat at most once.
WrittenAtMostOnce ==
  \A t \in Turns : t_writes[t] <= 1

\* 6. No persisted summary is lost: every held turn stays tracked in its
\*    owner's pending slot, every written turn has a write, non-written turns
\*    have zero writes, and a normal unsuppressed exit flushes on_screen.
NothingLost ==
  /\ \A t \in Turns :
       /\ (t_state[t] = "held" =>
             /\ t_owner[t] \in Agents
             /\ IsPending(pending[t_owner[t]])
             /\ pending_t[t_owner[t]] = t)
       /\ (t_state[t] = "written" => t_writes[t] >= 1)
       /\ (t_state[t] \in {"new", "run", "cancel", "cleared"} => t_writes[t] = 0)
  /\ (flags.exited /\ ~flags.live_suppressed) => ~IsPending(pending[on_screen])

\* 7. A prior pending summary is always flushed before the next turn starts
\*    (including on a `report: "final"` wake).
BeforeNextTurn ==
  ~flags.out_of_order

\* 8. One-place-only count: when `waiting_on` is shown on screen, the bottom
\*    right subtracts `waits[on_screen]` with saturation (preserving any other
\*    instance's wait `extra`); otherwise the bottom right keeps the full count.
OnePlaceOnly ==
  \A extra \in 0..1 :
    LET total == waits[on_screen] + extra
        shown == FooterWaitCount(on_screen, total)
    IN IF LiveRowKind(on_screen) = "waiting_on"
       THEN shown = extra
       ELSE shown = total

\* 9. Per-agent slot isolation: agents never share a pending turn, every
\*    pending slot points to an unwritten held turn owned by that agent, only
\*    `main` may await monitor restore, and each streaming agent owns one run.
PerAgentIsolation ==
  /\ \A a, b \in Agents :
       (a # b /\ IsPending(pending[a]) /\ IsPending(pending[b])) => pending_t[a] # pending_t[b]
  /\ \A a \in Agents :
       /\ (~IsPending(pending[a]) => pending_t[a] = 0)
       /\ (IsPending(pending[a]) =>
             /\ pending_t[a] \in Turns
             /\ t_owner[pending_t[a]] = a
             /\ t_state[pending_t[a]] = "held"
             /\ t_writes[pending_t[a]] = 0)
       /\ (IsAwaitMon(pending[a]) => a = "main")
       /\ Cardinality({t \in Turns : t_owner[t] = a /\ t_state[t] = "run"}) =
            (IF phase[a] = "streaming" THEN 1 ELSE 0)

(* ------------------------------ Liveness (1) ---------------------------- *)

\* Every held summary with no active waits (including on hidden `report: "never"`
\* parents) eventually leaves pending, and every post-resume monitor-restore
\* hold eventually clears (unless the process exits first or a restored monitor
\* becomes active).
EventuallyFlushed ==
  \A a \in Agents :
    /\ (pending[a] = "held" /\ waits[a] = 0 /\ ~flags.exited)
         ~> (~IsPending(pending[a]) \/ flags.exited \/ waits[a] > 0)
    /\ (IsAwaitMon(pending[a]) /\ ~flags.exited)
         ~> (~IsAwaitMon(pending[a]) \/ flags.exited)

=============================================================================
