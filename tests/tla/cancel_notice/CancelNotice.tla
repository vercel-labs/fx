---------------------------- MODULE CancelNotice ----------------------------
(***************************************************************************)
(* How a cancel whose turn's running rows said "Cancelling..." ends on the  *)
(* screen, in a session that keeps the cancel's mark (D108). The person    *)
(* presses Esc while a row runs (src/core/app/input_interrupt_runtime.zig  *)
(* cancelActiveOperation: notice "rows"). Each row can still end on its    *)
(* own, as the drains admit its terminal, or end cancelled. Once the mark  *)
(* is kept, the loop settles the notice (src/core/app/app_worker_runtime.zig*)
(* finishCancelNotice, src/ui/transcript/runtime.zig finishToolCancelling).*)
(* The turn's interrupted end closes any row still running as cancelled,   *)
(* and writes the turn's own line when the turn was marked for it          *)
(* (applyTurnFinishedLifecycle).                                            *)
(*                                                                          *)
(* Mode "design" is the fix; "current" is fx before it, whose settle shows  *)
(* Cancelled only on rows that still run; "mutant_no_memory" forgets that a *)
(* row already showed the cancel; "mutant_line_now" writes the line at the  *)
(* settle even while the turn's rows still come. "race_unknown_turn" is the *)
(* fix before the cancel key read its turn before it asked the worker to   *)
(* cancel: a worker that ended the turn first left the notice naming no    *)
(* turn (0), which the settle took for a turn whose end was on the screen. *)
(*                                                                          *)
(* The worker ends the turn before the screen shows its end: interrupted   *)
(* when a cancel reached it, completed otherwise. Esc can come in between, *)
(* while the rows still run on the screen and the worker has no turn; that *)
(* cancel stops nothing. The cancel key then names no turn. "rows_turn"    *)
(* names the turn of the rows it marks instead, and so can say Cancelled   *)
(* for a turn that completed (NoFalseCancel).                               *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Rows, Mode

ASSUME Mode \in {"design", "current", "mutant_no_memory", "mutant_line_now", "race_unknown_turn", "rows_turn"}

VARIABLES
    phase,      \* each row's call on the screen: "idle", "running", "ended"
    shown,      \* each row's text: "none", "cancelling", "ran", "cancelled"
    notice,     \* the agent's cancel notice: "none", "rows", "settled"
    kept,       \* the cancel's mark is synced or the turn's end saved
    marked,     \* the transcript waits to write the turn's line at its end
    remembered, \* the transcript remembers that it showed this turn's cancel
    ended,      \* the turn's interrupted end reached the screen
    line,       \* how many times the turn's own "Cancelled" line was written
    rowAfterLine, \* a row of the turn started below its line
    known,      \* the notice names its turn
    workerDone, \* the worker ended the turn; the screen may not show it yet
    outcome     \* how the worker ended it: "interrupted" or "completed"

vars == <<phase, shown, notice, kept, marked, remembered, ended, line, rowAfterLine, known, workerDone, outcome>>

Running == {r \in Rows : phase[r] = "running"}
CancelledRows == {r \in Rows : shown[r] = "cancelled"}

Init ==
    /\ phase = [r \in Rows |-> "idle"]
    /\ shown = [r \in Rows |-> "none"]
    /\ notice = "none"
    /\ kept = FALSE
    /\ marked = FALSE
    /\ remembered = FALSE
    /\ ended = FALSE
    /\ line = 0
    /\ rowAfterLine = FALSE
    /\ known = TRUE
    /\ workerDone = FALSE
    /\ outcome = "completed"

\* A row of the turn reaches the screen; the turn's calls go on until its end.
Start(r) ==
    /\ ~workerDone
    /\ phase[r] = "idle"
    /\ phase' = [phase EXCEPT ![r] = "running"]
    /\ rowAfterLine' = (rowAfterLine \/ line > 0)
    /\ UNCHANGED <<shown, notice, kept, marked, remembered, ended, line, known, workerDone, outcome>>

\* Esc while a row runs: each running row says "Cancelling...".
Esc ==
    /\ notice = "none"
    /\ ~ended
    /\ Running # {}
    /\ notice' = "rows"
    /\ shown' = [r \in Rows |-> IF r \in Running THEN "cancelling" ELSE shown[r]]
    /\ known' \in IF workerDone THEN {Mode = "rows_turn"}
                   ELSE IF Mode = "race_unknown_turn" THEN BOOLEAN ELSE {TRUE}
    /\ UNCHANGED <<phase, kept, marked, remembered, ended, line, rowAfterLine, workerDone, outcome>>

\* A row's own end. A row that already shows its cancelled end keeps it.
EndOwn(r) ==
    /\ phase[r] = "running"
    /\ phase' = [phase EXCEPT ![r] = "ended"]
    /\ shown' = [shown EXCEPT ![r] = IF shown[r] = "cancelled" THEN "cancelled" ELSE "ran"]
    /\ UNCHANGED <<notice, kept, marked, remembered, ended, line, rowAfterLine, known, workerDone, outcome>>

\* A row's end that says the cancel stopped it.
EndCancelled(r) ==
    /\ notice # "none"
    /\ ~workerDone \/ outcome = "interrupted"
    /\ phase[r] = "running"
    /\ phase' = [phase EXCEPT ![r] = "ended"]
    /\ shown' = [shown EXCEPT ![r] = "cancelled"]
    /\ remembered' = TRUE
    /\ UNCHANGED <<notice, kept, marked, ended, line, rowAfterLine, known, workerDone, outcome>>

Keep ==
    /\ notice = "rows"
    /\ ~kept
    /\ kept' = TRUE
    /\ UNCHANGED <<phase, shown, notice, marked, remembered, ended, line, rowAfterLine, known, workerDone, outcome>>

\* The loop settles the kept notice once (finishCancelNotice).
Settle ==
    /\ notice = "rows"
    /\ kept
    /\ notice' = "settled"
    /\ UNCHANGED <<phase, kept, ended, rowAfterLine, known, workerDone, outcome>>
    /\ IF Running # {}
       THEN \* presentActiveToolCancellation: every running row says Cancelled.
            /\ shown' = [r \in Rows |-> IF r \in Running THEN "cancelled" ELSE shown[r]]
            /\ marked' = TRUE
            /\ remembered' = TRUE
            /\ UNCHANGED line
       ELSE IF Mode = "current" \/ (remembered /\ Mode # "mutant_no_memory")
       THEN UNCHANGED <<shown, marked, remembered, line, known>>
       ELSE IF ~known /\ Mode # "race_unknown_turn"
       THEN \* A notice that names no turn writes no line.
            UNCHANGED <<shown, marked, remembered, line, known>>
       ELSE IF ~ended /\ known /\ Mode # "mutant_line_now"
       THEN \* The turn's end, still to come, writes the line after its rows.
            /\ marked' = TRUE
            /\ UNCHANGED <<shown, remembered, line, known>>
       ELSE /\ line' = line + 1
            /\ remembered' = TRUE
            /\ UNCHANGED <<shown, marked, known>>

\* The worker ends the turn: interrupted when the cancel reached it first.
WorkerEnds ==
    /\ ~workerDone
    /\ \E r \in Rows : phase[r] # "idle"
    /\ workerDone' = TRUE
    /\ outcome' = IF notice # "none" THEN "interrupted" ELSE "completed"
    /\ UNCHANGED <<phase, shown, notice, kept, marked, remembered, ended, line, rowAfterLine, known>>

\* The turn's end reaches the screen. An interrupted end closes the rows
\* still running as cancelled, and a turn marked for its line gets it unless
\* a row shows or waits on the cancel; a completed end closes them as they
\* ran and writes no line (applyTurnFinishedLifecycle).
EndTurn ==
    /\ workerDone
    /\ ~ended
    /\ ended' = TRUE
    /\ phase' = [r \in Rows |-> IF phase[r] = "running" THEN "ended" ELSE phase[r]]
    /\ IF outcome = "interrupted"
       THEN /\ shown' = [r \in Rows |-> IF phase[r] = "running" THEN "cancelled" ELSE shown[r]]
            /\ LET writes == marked /\ CancelledRows = {} /\ Running = {}
               IN /\ line' = IF writes THEN line + 1 ELSE line
                  /\ marked' = (marked /\ ~writes)
                  /\ remembered' = (remembered \/ writes \/ Running # {})
       ELSE /\ shown' = [r \in Rows |-> IF phase[r] = "running" /\ shown[r] # "cancelled" THEN "ran" ELSE shown[r]]
            /\ UNCHANGED <<line, marked, remembered>>
    /\ UNCHANGED <<notice, kept, rowAfterLine, known, workerDone, outcome>>

Next ==
    \/ \E r \in Rows : Start(r) \/ EndOwn(r) \/ EndCancelled(r)
    \/ Esc \/ Keep \/ Settle \/ WorkerEnds \/ EndTurn

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in [Rows -> {"idle", "running", "ended"}]
    /\ shown \in [Rows -> {"none", "cancelling", "ran", "cancelled"}]
    /\ notice \in {"none", "rows", "settled"}
    /\ line \in 0..2

\* A settled cancel of a turn that ended interrupted shows Cancelled: on a
\* row or on the turn's own line.
ShownAfterEnd == (notice = "settled" /\ ended /\ outcome = "interrupted") => (line > 0 \/ CancelledRows # {})

\* A turn that completed gets no "Cancelled" line.
NoFalseCancel == (ended /\ outcome = "completed") => line = 0

\* The turn says it was cancelled once: never its own line and a cancelled
\* row, and never two lines.
NoDoubleNotice == line <= 1 /\ ~(line > 0 /\ CancelledRows # {})

\* The turn's line comes after its rows.
LineLast == ~rowAfterLine

\* The turn's line waits for the kept cancel (D108).
LineAfterKept == line > 0 => kept
=============================================================================
