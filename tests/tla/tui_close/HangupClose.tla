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
(* - "bounded": the close as in "processing", which also stops every      *)
(*   child; with no turn running, `closeOnHangup(false)` sets the         *)
(*   deadline, stops every child bounded by it, and the hang-up then      *)
(*   takes TuiClose.tla design "c"'s bounded exit in place of the normal  *)
(*   shutdown. The exit commits every finished turn in time, or the       *)
(*   watchdog cuts it at CutTime, and the cut's saveAndStop marks each    *)
(*   finished turn's open session turn closed, so the next launch resumes *)
(*   it ("marked"). Time is in ticks of 250 ms, as in TuiClose.tla:       *)
(*   Deadline 5 (1250 ms, when every wait ends), CutTime 4 (deadline -    *)
(*   250).                                                                 *)
(*                                                                         *)
(* Rules, checked once fx has ended:                                      *)
(* - RunningResumes: every turn running at the hang-up is left open and   *)
(*   saved clean, not cancelled and not counted as a crash (Resume.tla     *)
(*   Close, NoFalseCrash).                                                 *)
(* - IdleCloseIsGraceful: with no turn running, the hang-up runs the      *)
(*   normal shutdown, which commits every finished turn, or, for          *)
(*   "bounded", the bounded exit, which ends by the deadline.             *)
(* - FinishedCommitted: every finished turn is committed. The close path  *)
(*   breaks it when another agent's turn runs: a known limit today and in *)
(*   design a, since applying events needs the main loop and its screen.  *)
(* - ExitWithinBudget: the bounded exit never runs past the deadline      *)
(*   (TuiClose.tla ExitWithinBudget).                                     *)
(* - ChildrenStopped: no child fx started runs once fx ended              *)
(*   (tests/tla/recovery/HeadlessClose.tla ChildrenStopped). Only the     *)
(*   "bounded" gate starts the child.                                     *)
(*                                                                         *)
(* Bug plants one defect: "close_skips_children", the close saves only    *)
(* main's request, so another agent's request is left as a crash; or      *)
(* "no_deadline", the bounded exit has no watchdog.                       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Agents,   \* such as {"main", "inst", "sub"}
    Gate,     \* "main_only", "processing", or "any_turn"
    Bug       \* "none" or "close_skips_children"

ASSUME /\ "main" \in Agents
       /\ Gate \in {"main_only", "processing", "any_turn", "bounded"}
       /\ Bug \in {"none", "close_skips_children", "no_deadline"}

Sts  == {"idle", "run", "finished", "applied"}
Outs == {"none", "clean", "cancelled", "crashed", "committed", "uncommitted", "marked"}

\* closer.zig in ticks of 250 ms: the waits' end (`waitsEndFrom`), and the
\* watchdog's cut.
Deadline == 5
CutTime == 4

VARIABLES
    phase,   \* "run", "exiting" (the bounded exit), or "ended"
    st,      \* each agent's turn
    out,     \* what the next launch finds for each agent's turn
    path,    \* "none", "close", "shutdown", "exit" (the bounded exit ended
             \* in time), or "cut" (the watchdog ended it): how fx ended
    clock,   \* ticks since the bounded exit began
    kid      \* a child fx started: "none", "running", "stopped"

vars == <<phase, st, out, path, clock, kid>>

TypeOK ==
    /\ phase \in {"run", "exiting", "ended"}
    /\ st \in [Agents -> Sts]
    /\ out \in [Agents -> Outs]
    /\ path \in {"none", "close", "shutdown", "exit", "cut"}
    /\ clock \in 0..(Deadline + 1)
    /\ kid \in {"none", "running", "stopped"}

Init ==
    /\ phase = "run"
    /\ st = [a \in Agents |-> "idle"]
    /\ out = [a \in Agents |-> "none"]
    /\ path = "none"
    /\ clock = 0
    /\ kid = "none"

\* A turn starts on agent a.
Start(a) ==
    /\ phase = "run" /\ st[a] = "idle"
    /\ st' = [st EXCEPT ![a] = "run"]
    /\ UNCHANGED <<phase, out, path, clock, kid>>

\* The worker ends the turn and pushes `turn_finished`.
Finish(a) ==
    /\ phase = "run" /\ st[a] = "run"
    /\ st' = [st EXCEPT ![a] = "finished"]
    /\ UNCHANGED <<phase, out, path, clock, kid>>

\* The main loop applies `turn_finished` and commits the turn.
Apply(a) ==
    /\ phase = "run" /\ st[a] = "finished"
    /\ st' = [st EXCEPT ![a] = "applied"]
    /\ UNCHANGED <<phase, out, path, clock, kid>>

\* fx starts a child: a hook, a command, a server.
KidStart ==
    /\ Gate = "bounded" /\ phase = "run" /\ kid = "none"
    /\ kid' = "running"
    /\ UNCHANGED <<phase, st, out, path, clock>>

Closes ==
    CASE Gate = "main_only" -> st["main"] = "run"
      [] Gate \in {"processing", "bounded"} -> \E a \in Agents : st[a] = "run"
      [] Gate = "any_turn" -> \E a \in Agents : st[a] \in {"run", "finished"}

\* The terminal hangs up. For "bounded", both paths stop every child first:
\* the close's saveAndStop, or `closeOnHangup(false)`'s stop.
HangUp ==
    /\ phase = "run"
    /\ phase' = IF ~Closes /\ Gate = "bounded" THEN "exiting" ELSE "ended"
    /\ kid' = IF kid = "running" THEN "stopped" ELSE kid
    /\ IF Closes
       THEN /\ path' = "close"
            /\ out' = [a \in Agents |->
                         CASE st[a] = "run" ->
                                IF Bug = "close_skips_children" /\ a # "main" THEN "crashed" ELSE "clean"
                           [] st[a] = "finished" -> "uncommitted"
                           [] st[a] = "applied" -> "committed"
                           [] OTHER -> "none"]
       ELSE IF Gate = "bounded"
       THEN /\ path' = "exit"
            /\ UNCHANGED out
       ELSE /\ path' = "shutdown"
            /\ out' = [a \in Agents |->
                         CASE st[a] = "run" -> "cancelled"
                           [] st[a] \in {"finished", "applied"} -> "committed"
                           [] OTHER -> "none"]
    /\ UNCHANGED <<st, clock>>

\* The bounded exit gets through in time: main commits every finished
\* turn, closes the sessions, saves and stops, and ends fx.
ExitDone ==
    /\ phase = "exiting"
    /\ phase' = "ended"
    /\ out' = [a \in Agents |->
                 IF st[a] \in {"finished", "applied"} THEN "committed" ELSE "none"]
    /\ UNCHANGED <<st, path, clock, kid>>

\* The watchdog cuts the exit at CutTime; its saveAndStop, done by the
\* deadline, marks each open session turn closed: a finished turn main has
\* not committed yet.
Cut ==
    /\ phase = "exiting" /\ clock >= CutTime /\ Bug # "no_deadline"
    /\ phase' = "ended" /\ path' = "cut"
    /\ out' = [a \in Agents |->
                 CASE st[a] = "finished" -> "marked"
                   [] st[a] = "applied" -> "committed"
                   [] OTHER -> "none"]
    /\ UNCHANGED <<st, clock, kid>>

\* Time passes during the exit, but not past a due watchdog.
Tick ==
    /\ phase = "exiting" /\ clock < Deadline + 1
    /\ (clock < CutTime \/ Bug = "no_deadline")
    /\ clock' = clock + 1
    /\ UNCHANGED <<phase, st, out, path, kid>>

Done ==
    /\ phase = "ended"
    /\ UNCHANGED vars

Next ==
    \/ \E a \in Agents : Start(a) \/ Finish(a) \/ Apply(a)
    \/ KidStart
    \/ HangUp
    \/ ExitDone \/ Cut \/ Tick
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules.                                                                  *)

RunningResumes ==
    phase = "ended" => \A a \in Agents : out[a] \notin {"cancelled", "crashed"}

IdleCloseIsGraceful ==
    phase = "ended" /\ (\A a \in Agents : st[a] # "run")
        => path \in {"shutdown", "exit", "cut"}

FinishedCommitted ==
    phase = "ended" => \A a \in Agents : out[a] # "uncommitted"

ExitWithinBudget == phase = "exiting" => clock <= Deadline

ChildrenStopped == phase = "ended" => kid # "running"

=============================================================================
