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
(* - OneCloser: one of the hang-up's own close (`closer.claimClose`), the *)
(*   closer thread, and main's exit ends fx (TuiClose.tla OneCloser). The *)
(*   window's SIGHUP often comes with the hang-up, after it.              *)
(* - LastWords: once fx ended after the bounded exit began, it said the   *)
(*   exit's last words, on its own end and on a cut (TuiClose.tla         *)
(*   LastWords). The exit keeps them before it begins ("starting").       *)
(*                                                                         *)
(* Bug plants one defect: "close_skips_children", the close saves only    *)
(* main's request, so another agent's request is left as a crash;         *)
(* "no_deadline", the bounded exit has no watchdog; "begin_before_words", *)
(* the exit begins before it keeps its last words; or "close_during_exit", *)
(* the closer acts on the hang-up's own claim as on a signal's.           *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Agents,   \* such as {"main", "inst", "sub"}
    Gate,     \* "main_only", "processing", or "any_turn"
    Bug       \* "none" or "close_skips_children"

ASSUME /\ "main" \in Agents
       /\ Gate \in {"main_only", "processing", "any_turn", "bounded"}
       /\ Bug \in {"none", "close_skips_children", "no_deadline", "begin_before_words", "close_during_exit"}

Sts  == {"idle", "run", "finished", "applied"}
Outs == {"none", "clean", "cancelled", "crashed", "committed", "uncommitted", "marked"}

\* closer.zig in ticks of 250 ms: the waits' end (`waitsEndFrom`), and the
\* watchdog's cut.
Deadline == 5
CutTime == 4

VARIABLES
    phase,   \* "run", "closing" (the hang-up's own close saves), "starting"
             \* (the bounded exit keeps its last words, not begun yet),
             \* "exiting" (the bounded exit), or "ended"
    st,      \* each agent's turn
    out,     \* what the next launch finds for each agent's turn
    path,    \* "none", "close", "shutdown", "exit" (the bounded exit ended
             \* in time), or "cut" (the watchdog ended it): how fx ended
    clock,   \* ticks since the bounded exit began
    kid,     \* a child fx started: "none", "running", "stopped"
    claim,   \* who ends fx: "free", "close" (close_taken), "running"
             \* (exit_running), "done" (main's exit ended it), "cut"
    enders,  \* which of "hangup", "closer", and "main" ended fx
    words,   \* the exit's last words: "none" or "kept"
    said,    \* what fx said as it ended: "none", "full", or "nothing"
    began    \* the bounded exit began (`closer.beginExit`)

endVars == <<claim, enders, words, said, began>>

vars == <<phase, st, out, path, clock, kid, endVars>>

TypeOK ==
    /\ phase \in {"run", "closing", "starting", "exiting", "ended"}
    /\ st \in [Agents -> Sts]
    /\ out \in [Agents -> Outs]
    /\ path \in {"none", "close", "shutdown", "exit", "cut"}
    /\ clock \in 0..(Deadline + 1)
    /\ kid \in {"none", "running", "stopped"}
    /\ claim \in {"free", "close", "running", "done", "cut"}
    /\ enders \in SUBSET {"hangup", "closer", "main"}
    /\ words \in {"none", "kept"} /\ said \in {"none", "full", "nothing"}
    /\ began \in BOOLEAN

Init ==
    /\ phase = "run"
    /\ st = [a \in Agents |-> "idle"]
    /\ out = [a \in Agents |-> "none"]
    /\ path = "none"
    /\ clock = 0
    /\ kid = "none"
    /\ claim = "free" /\ enders = {} /\ words = "none" /\ said = "none"
    /\ began = FALSE

\* A turn starts on agent a.
Start(a) ==
    /\ phase = "run" /\ st[a] = "idle"
    /\ st' = [st EXCEPT ![a] = "run"]
    /\ UNCHANGED <<phase, out, path, clock, kid, endVars>>

\* The worker ends the turn and pushes `turn_finished`.
Finish(a) ==
    /\ phase = "run" /\ st[a] = "run"
    /\ st' = [st EXCEPT ![a] = "finished"]
    /\ UNCHANGED <<phase, out, path, clock, kid, endVars>>

\* The main loop applies `turn_finished` and commits the turn.
Apply(a) ==
    /\ phase = "run" /\ st[a] = "finished"
    /\ st' = [st EXCEPT ![a] = "applied"]
    /\ UNCHANGED <<phase, out, path, clock, kid, endVars>>

\* fx starts a child: a hook, a command, a server.
KidStart ==
    /\ Gate = "bounded" /\ phase = "run" /\ kid = "none"
    /\ kid' = "running"
    /\ UNCHANGED <<phase, st, out, path, clock, endVars>>

Closes ==
    CASE Gate = "main_only" -> st["main"] = "run"
      [] Gate \in {"processing", "bounded"} -> \E a \in Agents : st[a] = "run"
      [] Gate = "any_turn" -> \E a \in Agents : st[a] \in {"run", "finished"}

\* The terminal hangs up. For "bounded", both paths stop every child first:
\* the close's saveAndStop, or `closeOnHangup(false)`'s stop. The close
\* takes the end of fx on main's thread (`closer.claimClose`), saves, and
\* ends fx by SIGHUP (CloseEnd). The bounded exit first keeps its last words,
\* then begins (`app_lifecycle.beginExit`); begin_before_words plants the
\* old order, an exit that begins before it keeps them.
HangUp ==
    /\ phase = "run"
    /\ kid' = IF kid = "running" THEN "stopped" ELSE kid
    /\ IF Closes
       THEN /\ phase' = "closing" /\ path' = "close"
            /\ claim' = "close" /\ enders' = {"hangup"}
            /\ out' = [a \in Agents |->
                         CASE st[a] = "run" ->
                                IF Bug = "close_skips_children" /\ a # "main" THEN "crashed" ELSE "clean"
                           [] st[a] = "finished" -> "uncommitted"
                           [] st[a] = "applied" -> "committed"
                           [] OTHER -> "none"]
            /\ UNCHANGED <<words, said, began>>
       ELSE IF Gate = "bounded"
       THEN /\ path' = "exit"
            /\ IF Bug = "begin_before_words"
               THEN phase' = "exiting" /\ claim' = "running" /\ began' = TRUE
               ELSE phase' = "starting" /\ UNCHANGED <<claim, began>>
            /\ UNCHANGED <<out, enders, words, said>>
       ELSE /\ phase' = "ended" /\ path' = "shutdown"
            /\ out' = [a \in Agents |->
                         CASE st[a] = "run" -> "cancelled"
                           [] st[a] \in {"finished", "applied"} -> "committed"
                           [] OTHER -> "none"]
            /\ UNCHANGED endVars
    /\ UNCHANGED <<st, clock>>

\* The hang-up's own close ends fx by SIGHUP.
CloseEnd ==
    /\ phase = "closing"
    /\ phase' = "ended"
    /\ UNCHANGED <<st, out, path, clock, kid, endVars>>

\* The exit keeps its last words: the count of the prompts it drops, and a
\* resume line when one was asked for. Under begin_before_words it runs
\* already, and a cut may come first.
Keep ==
    /\ words = "none"
    /\ \/ phase = "starting"
       \/ phase = "exiting" /\ claim = "running"
    /\ words' = "kept"
    /\ UNCHANGED <<phase, st, out, path, clock, kid, claim, enders, said, began>>

\* `closer.beginExit`: exit_running, and the deadline starts.
Begin ==
    /\ phase = "starting" /\ words = "kept" /\ claim = "free"
    /\ phase' = "exiting" /\ claim' = "running" /\ began' = TRUE /\ clock' = 0
    /\ UNCHANGED <<st, out, path, kid, enders, words, said>>

\* The bounded exit gets through in time: main commits every finished
\* turn, closes the sessions, saves and stops, and ends fx with its own last
\* words. Main kept them before its later steps.
ExitDone ==
    /\ phase = "exiting" /\ claim = "running" /\ words = "kept"
    /\ phase' = "ended" /\ claim' = "done" /\ enders' = enders \cup {"main"}
    /\ said' = "full"
    /\ out' = [a \in Agents |->
                 IF st[a] \in {"finished", "applied"} THEN "committed" ELSE "none"]
    /\ UNCHANGED <<st, path, clock, kid, words, began>>

\* The closer cuts the exit, at CutTime or on the window's SIGHUP; its
\* saveAndStop, done by the deadline, marks each open session turn closed: a
\* finished turn main has not committed yet. It says the words main kept.
CutOut == [a \in Agents |->
             CASE st[a] = "finished" -> "marked"
               [] st[a] = "applied" -> "committed"
               [] OTHER -> "none"]

CutBy ==
    /\ phase' = "ended" /\ path' = "cut" /\ claim' = "cut"
    /\ enders' = enders \cup {"closer"}
    /\ said' = IF words = "kept" THEN "full" ELSE "nothing"
    /\ out' = CutOut
    /\ UNCHANGED <<st, clock, kid, words, began>>

Cut ==
    /\ phase = "exiting" /\ claim = "running" /\ clock >= CutTime /\ Bug # "no_deadline"
    /\ CutBy

\* The window's SIGHUP, after the hang-up. During the hang-up's own close it
\* changes nothing (`closer.handler` finds close_taken), except under
\* close_during_exit, where the closer also saves and ends fx. During the
\* exit it cuts it; before the exit began, the closer closes fx.
Sighup ==
    /\ \/ phase = "closing" /\ Bug = "close_during_exit" /\ "closer" \notin enders
          /\ enders' = enders \cup {"closer"}
          /\ UNCHANGED <<phase, st, out, path, clock, kid, claim, words, said, began>>
       \/ phase = "exiting" /\ claim = "running" /\ CutBy
       \/ phase = "starting" /\ claim = "free" /\ CutBy

\* Time passes during the exit, but not past a due watchdog.
Tick ==
    /\ phase = "exiting" /\ clock < Deadline + 1
    /\ (clock < CutTime \/ Bug = "no_deadline")
    /\ clock' = clock + 1
    /\ UNCHANGED <<phase, st, out, path, kid, endVars>>

Done ==
    /\ phase = "ended"
    /\ UNCHANGED vars

Next ==
    \/ \E a \in Agents : Start(a) \/ Finish(a) \/ Apply(a)
    \/ KidStart
    \/ HangUp \/ CloseEnd \/ Keep \/ Begin \/ Sighup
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

OneCloser == Cardinality(enders) <= 1

LastWords == (phase = "ended" /\ began) => said = "full"

=============================================================================
