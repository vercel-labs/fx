---------------------------- MODULE HangupClose ----------------------------
(***************************************************************************)
(* Which agents a closed window saves when the TUI's terminal hangs up.   *)
(*                                                                         *)
(* TuiClose.tla models the close signals, the tty, and the screen of one  *)
(* turn; Resume.tla models one session across processes. This model takes *)
(* the agents of one process: main, another instance, and a subagent, each *)
(* with at most one turn, and the moment the terminal hangs up             *)
(* (app_entry_runtime.zig, `isTerminalHangUp`, then `App.closeOnHangup`).  *)
(*                                                                         *)
(* Each agent's turn is idle, running (a model request may be in flight),  *)
(* finished (the worker ended it and pushed `turn_finished`, which the     *)
(* main loop has not applied, so the turn is not committed yet), or        *)
(* applied (committed).                                                    *)
(*                                                                         *)
(* At the hang-up fx takes one of two paths:                              *)
(* - The close (app_lifecycle.zig `closeOnHangup` with its gate true):    *)
(*   `RequestRecovery.closeActive` saves every registered request clean,   *)
(*   then fx ends by SIGHUP with `_exit`. A running turn stays open with  *)
(*   its request saved clean, and the next launch resumes main's and an    *)
(*   instance's turn; a subagent's work then ends interrupted, outside     *)
(*   this model. A finished turn that was not applied is never committed.  *)
(* - The normal shutdown (gate false): every running turn is cancelled,   *)
(*   as Esc does (`stopChildren`, `requestShutdown`), and every finished  *)
(*   turn is applied and committed.                                        *)
(*                                                                         *)
(* Gate picks the close's condition:                                      *)
(* - "main_only": main's worker runs a turn (fx before this change).      *)
(* - "processing": any agent's worker runs a turn (design a).             *)
(* - "any_turn": `anyTurnRunning`, which also counts events the main loop  *)
(*   has not applied (design b).                                          *)
(*                                                                         *)
(* Rules, checked once fx has ended:                                      *)
(* - RunningResumes: every turn running at the hang-up is left open and   *)
(*   saved clean, not cancelled and not counted as a crash (Resume.tla     *)
(*   Close, NoFalseCrash).                                                 *)
(* - IdleCloseIsGraceful: with no turn running, the hang-up runs the      *)
(*   normal shutdown, which commits every finished turn.                  *)
(* - FinishedCommitted: every finished turn is committed. The close path  *)
(*   breaks it when another agent's turn runs: a known limit today and in *)
(*   design a, since applying events needs the main loop and its screen.  *)
(*                                                                         *)
(* Bug plants one defect: "close_skips_children", the close saves only    *)
(* main's request, so another agent's request is left as a crash.         *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Agents,   \* such as {"main", "inst", "sub"}
    Gate,     \* "main_only", "processing", or "any_turn"
    Bug       \* "none" or "close_skips_children"

ASSUME /\ "main" \in Agents
       /\ Gate \in {"main_only", "processing", "any_turn"}
       /\ Bug \in {"none", "close_skips_children"}

Sts  == {"idle", "run", "finished", "applied"}
Outs == {"none", "clean", "cancelled", "crashed", "committed", "uncommitted"}

VARIABLES
    phase,   \* "run" or "ended"
    st,      \* each agent's turn
    out,     \* what the next launch finds for each agent's turn
    path     \* "none", "close", or "shutdown": how fx ended

vars == <<phase, st, out, path>>

TypeOK ==
    /\ phase \in {"run", "ended"}
    /\ st \in [Agents -> Sts]
    /\ out \in [Agents -> Outs]
    /\ path \in {"none", "close", "shutdown"}

Init ==
    /\ phase = "run"
    /\ st = [a \in Agents |-> "idle"]
    /\ out = [a \in Agents |-> "none"]
    /\ path = "none"

\* A turn starts on agent a.
Start(a) ==
    /\ phase = "run" /\ st[a] = "idle"
    /\ st' = [st EXCEPT ![a] = "run"]
    /\ UNCHANGED <<phase, out, path>>

\* The worker ends the turn and pushes `turn_finished`.
Finish(a) ==
    /\ phase = "run" /\ st[a] = "run"
    /\ st' = [st EXCEPT ![a] = "finished"]
    /\ UNCHANGED <<phase, out, path>>

\* The main loop applies `turn_finished` and commits the turn.
Apply(a) ==
    /\ phase = "run" /\ st[a] = "finished"
    /\ st' = [st EXCEPT ![a] = "applied"]
    /\ UNCHANGED <<phase, out, path>>

Closes ==
    CASE Gate = "main_only" -> st["main"] = "run"
      [] Gate = "processing" -> \E a \in Agents : st[a] = "run"
      [] Gate = "any_turn" -> \E a \in Agents : st[a] \in {"run", "finished"}

\* The terminal hangs up.
HangUp ==
    /\ phase = "run"
    /\ phase' = "ended"
    /\ IF Closes
       THEN /\ path' = "close"
            /\ out' = [a \in Agents |->
                         CASE st[a] = "run" ->
                                IF Bug = "close_skips_children" /\ a # "main" THEN "crashed" ELSE "clean"
                           [] st[a] = "finished" -> "uncommitted"
                           [] st[a] = "applied" -> "committed"
                           [] OTHER -> "none"]
       ELSE /\ path' = "shutdown"
            /\ out' = [a \in Agents |->
                         CASE st[a] = "run" -> "cancelled"
                           [] st[a] \in {"finished", "applied"} -> "committed"
                           [] OTHER -> "none"]
    /\ UNCHANGED st

Done ==
    /\ phase = "ended"
    /\ UNCHANGED vars

Next ==
    \/ \E a \in Agents : Start(a) \/ Finish(a) \/ Apply(a)
    \/ HangUp
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules.                                                                  *)

RunningResumes ==
    phase = "ended" => \A a \in Agents : out[a] \notin {"cancelled", "crashed"}

IdleCloseIsGraceful ==
    phase = "ended" /\ (\A a \in Agents : st[a] # "run") => path = "shutdown"

FinishedCommitted ==
    phase = "ended" => \A a \in Agents : out[a] # "uncommitted"

=============================================================================
