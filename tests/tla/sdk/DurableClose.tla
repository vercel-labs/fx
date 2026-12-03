---------------------------- MODULE DurableClose ----------------------------
(***************************************************************************)
(* DurableHandOff.tla with the host closing its agent (`close()` in         *)
(* sdk/durable.js). The close lets go of the agent's sessions, then waits   *)
(* for the turns it runs to end or for another process to take them, for    *)
(* the budget a hand-off gets by default (`defaultHandOffMs`, 250 ms). Then *)
(* it cuts the turns off, as handOff() does: each worker is asked to stop,  *)
(* and close returns. A cut turn stays in the log, so a later open resumes  *)
(* it.                                                                       *)
(*                                                                          *)
(* A turn's model request may stall for ever: no fairness condition here    *)
(* makes a turn move, so only the budget can end a close that a turn holds. *)
(* CloseBug = "unbounded" is the wait before this change: close waits for   *)
(* the turns and never cuts them off. It fails CloseEnds only; the hand-off  *)
(* rules of DurableHandOff.tla still hold under it.                          *)
(***************************************************************************)
EXTENDS DurableHandOff

CONSTANT CloseBug   \* "none" is the design; "unbounded" is the wait before the fix; "early" closes once the workers are idle

ASSUME CloseBug \in {"none", "unbounded", "early"}

VARIABLES closing, budget, closed

cvars == <<hvars, closing, budget, closed>>

CInit == HInit /\ closing = FALSE /\ budget = FALSE /\ closed = FALSE

\* Every worker is idle: none has started, or each has ended or stopped.
Idle == \A w \in Workers : pc[w] \in {"none", "done", "stopped"}

StartClose ==
    /\ ~closing
    /\ closing' = TRUE
    /\ UNCHANGED <<hvars, budget, closed>>

\* The budget a hand-off gets passes.
PassBudget ==
    /\ closing
    /\ ~budget
    /\ budget' = TRUE
    /\ UNCHANGED <<hvars, closing, closed>>

\* The turn ended in the log, here or in another process, so close returns. The
\* planted "early" bug returns as soon as the workers are idle, before that.
Drained ==
    /\ closing
    /\ ~closed
    /\ Idle
    /\ (CloseBug = "early" \/ progress = "done")
    /\ closed' = TRUE
    /\ UNCHANGED <<hvars, closing, budget>>

\* The budget passed with turns still running: cut them off, as handOff()
\* does, and return. Only the design has this step.
CutAtBudget ==
    /\ CloseBug = "none"
    /\ closing
    /\ budget
    /\ ~closed
    /\ asked' = [w \in Workers |-> TRUE]
    /\ closed' = TRUE
    \* The cut is no action a worker took, so the last action names no worker.
    /\ act' = [name |-> "Expire", w |-> None]
    /\ UNCHANGED <<pc, epoch, frozen, lease, progress, runs, ids, ui, freezes, froze, chain, cutoffs, seen, lapse, closing, budget>>

CNext ==
    \/ (HNext /\ UNCHANGED <<closing, budget, closed>>)
    \/ StartClose
    \/ PassBudget
    \/ Drained
    \/ CutAtBudget

CSpec == CInit /\ [][CNext]_cvars /\ WF_cvars(PassBudget) /\ WF_cvars(CutAtBudget)

\* A close that starts always returns.
CloseEnds == [](closing => <>closed)

\* A close returns only once its turn has ended in the log, or once the budget has passed.
CloseWaitsForTurn == closed => (progress = "done" \/ budget)

\* A witness: a close that returns is reachable, so the property is not vacuous.
NotClosed == ~closed

=============================================================================
