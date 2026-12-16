------------------------------ MODULE TuiRelaunch ------------------------------
(***************************************************************************)
(* How a relaunch ends the TUI when the exit's deadline cuts it.           *)
(*                                                                         *)
(* An automatic upgrade, Ctrl+G, or the picker's folder restart (D112)     *)
(* commits a relaunch before the terminal is torn down (`req` =            *)
(* "committed"). The kind changes no step: each is prepared before the     *)
(* exit begins (`app_entry_runtime.deadlineRestart`), and the cut runs     *)
(* whichever was committed; an upgrade goes ahead of a folder restart, and *)
(* that folder restart's words go out before the exec, as main's end      *)
(* writes them. The exit that then ends fx saves                           *)
(* and stops, restores the tty and screen, and execs the new fx once. Each *)
(* end is one of three: main's own end (`exit` reaches "claimed"), the     *)
(* closer's cut at the deadline ("cut": its watchdog, or main's cutExit),  *)
(* or a close signal that wins before the deadline ("signal").             *)
(* TuiClose.tla models the ends, the tty, and the last words; this model   *)
(* adds the relaunch.                                                      *)
(*                                                                         *)
(* Today's code (`Design` = "current") ends a cut with _exit(0) and never  *)
(* execs, so a committed relaunch is lost. Design "a" execs once at the    *)
(* cut, after its save and tty restore, as main's end does. A failed exec  *)
(* prints its error and one resume line: an upgrade's names the session it *)
(* would resume, a folder restart's the session it opens. A replaced fx    *)
(* prints no resume line, as main's relaunch does today. A close signal    *)
(* ends fx without an exec in every design.                                *)
(*                                                                         *)
(* Rules, each an invariant:                                               *)
(* - ExecOnce: at most one exec attempt.                                   *)
(* - ExecAfterTeardown: an exec runs only after the save and the tty       *)
(*   restore.                                                              *)
(* - ExecOnlyCommitted: an ordinary quit and a cancelled update never exec.*)
(* - RelaunchOnce: a committed relaunch, when main's end or the cut ends   *)
(*   fx, execs exactly once.                                               *)
(* - SignalNoRelaunch: a close signal that wins ends fx without an exec.   *)
(* - ResumeOnce: no end writes two resume lines.                           *)
(* - FailureReported: a failed exec prints its error and one resume line.  *)
(*                                                                         *)
(* Witnesses (`CutNeverExecs`, `CutNeverFails`) must be violated: they    *)
(* show that the cut's exec and its failed exec are reachable.             *)
(*                                                                         *)
(* Abstractions. The deadline is not modeled: Cut is possible at any time  *)
(* after the exit began, which covers every deadline cut. TuiClose.tla     *)
(* keeps the clock for ExitWithinBudget. A Ctrl+G commit or cancel happens *)
(* only before the exit begins, since the input loop stops at the exit.    *)
(* The signal closer runs as one step, as in TuiClose.tla's Ideal runs; a  *)
(* signal never execs, so its order against the other steps does not      *)
(* matter here.                                                            *)
(*                                                                         *)
(* Bug plants one defect in a design. Each config names the one rule that  *)
(* must catch it.                                                          *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Design,  \* "current": a cut ends without a relaunch, as today. "a": it execs too.
    Bug      \* one planted defect, or "none"

\* exec_before_restore: main's end execs before the tty restore.
\* cut_exec_before_save: the cut restores the tty and execs before its save.
\* signal_relaunches: a close signal that wins execs a committed relaunch.
\* cancel_relaunches: main's end execs a cancelled relaunch too.
\* exec_fail_two_lines: a failed exec prints the resume line twice.
\* double_exec: main's end still runs after the cut has ended fx.
Bugs == {"none", "exec_before_restore", "cut_exec_before_save", "signal_relaunches",
         "cancel_relaunches", "exec_fail_two_lines", "double_exec"}

ASSUME Design \in {"current", "a"} /\ Bug \in Bugs

VARIABLES
    req,       \* "none", "committed" (a relaunch waits), or "cancelled" (Ctrl+G)
    exit,      \* the end of fx's claim: "idle", "running" (the exit began),
               \* "finishing" (main took its end), "claimed" (main saved),
               \* "cut" (the deadline cut), or "signal" (a close signal won)
    saved,     \* saveAndStop ran
    restored,  \* the tty and screen are the ones fx found
    execs,     \* exec attempts
    res,       \* "none", "ok" (the exec replaced fx), or "failed"
    errors,    \* error lines written
    lines,     \* resume lines written
    ended,     \* fx ended: by an exec, an exit, or a signal
    ender      \* "none", "main", "cut", or "signal"

vars == <<req, exit, saved, restored, execs, res, errors, lines, ended, ender>>

TypeOK ==
    /\ req \in {"none", "committed", "cancelled"}
    /\ exit \in {"idle", "running", "finishing", "claimed", "cut", "signal"}
    /\ saved \in BOOLEAN
    /\ restored \in BOOLEAN
    /\ execs \in 0..2
    /\ res \in {"none", "ok", "failed"}
    /\ errors \in 0..2
    /\ lines \in 0..2
    /\ ended \in BOOLEAN
    /\ ender \in {"none", "main", "cut", "signal"}

Init ==
    /\ req = "none"
    /\ exit = "idle"
    /\ saved = FALSE
    /\ restored = FALSE
    /\ execs = 0
    /\ res = "none"
    /\ errors = 0
    /\ lines = 0
    /\ ended = FALSE
    /\ ender = "none"

\* Whether main's end and the cut exec a request, and how many resume lines a failed exec writes.
MainRelaunches == IF Bug = "cancel_relaunches" THEN req # "none" ELSE req = "committed"
CutRelaunches == Design = "a" /\ req = "committed"
SignalRelaunches == Bug = "signal_relaunches" /\ req = "committed"
FailLines == IF Bug = "exec_fail_two_lines" THEN 2 ELSE 1

\* An end that does not exec: fx writes its resume line once.
NoRelaunch ==
    /\ execs' = execs
    /\ res' = res
    /\ errors' = errors
    /\ lines' = lines + 1

\* One exec attempt. "ok" replaces fx; "failed" prints its error and one resume line.
Attempt(r) ==
    /\ execs < 2
    /\ execs' = execs + 1
    /\ res' = r
    /\ errors' = IF r = "failed" THEN errors + 1 ELSE errors
    /\ lines' = IF r = "failed" THEN lines + FailLines ELSE lines

\* Ctrl+G, an automatic upgrade, or the folder restart commits a relaunch; a second Ctrl+G cancels an update's.
\* Both come before the exit, since the input loop stops at it.
Commit ==
    /\ exit = "idle" /\ req = "none"
    /\ req' = "committed"
    /\ UNCHANGED <<exit, saved, restored, execs, res, errors, lines, ended, ender>>

Cancel ==
    /\ exit = "idle" /\ req = "committed"
    /\ req' = "cancelled"
    /\ UNCHANGED <<exit, saved, restored, execs, res, errors, lines, ended, ender>>

\* An ordinary quit or an upgrade relaunch begins the exit.
KeyExit ==
    /\ exit = "idle"
    /\ exit' = "running"
    /\ UNCHANGED <<req, saved, restored, execs, res, errors, lines, ended, ender>>

\* main's FinishStart: the exit takes its end, and a close signal changes nothing.
MainFinish ==
    /\ exit = "running"
    /\ exit' = "finishing"
    /\ UNCHANGED <<req, saved, restored, execs, res, errors, lines, ended, ender>>

\* main's MainSave: saveAndStop, then the claim (exit_claimed).
MainSave ==
    /\ exit = "finishing" /\ ~saved
    /\ saved' = TRUE
    /\ exit' = "claimed"
    /\ UNCHANGED <<req, restored, execs, res, errors, lines, ended, ender>>

\* main releases the tty at any time from the exit's start until an end.
MainRestore ==
    /\ exit \in {"running", "finishing", "claimed"} /\ ~restored /\ ~ended
    /\ restored' = TRUE
    /\ UNCHANGED <<req, exit, saved, execs, res, errors, lines, ended, ender>>

\* main's own end: after its save and the tty restore, it execs a committed request.
MainEnd ==
    /\ exit \in IF Bug = "double_exec" THEN {"claimed", "cut"} ELSE {"claimed"}
    /\ saved
    /\ (restored \/ Bug = "exec_before_restore")
    /\ (~ended \/ (Bug = "double_exec" /\ ender = "cut"))
    /\ ended' = TRUE
    /\ ender' = "main"
    /\ IF MainRelaunches THEN (\E r \in {"ok", "failed"} : Attempt(r)) ELSE NoRelaunch
    /\ UNCHANGED <<req, exit, saved, restored>>

\* The closer's watchdog, or main's cutExit, at the deadline (exit_running to deadline_cut).
Cut ==
    /\ exit = "running"
    /\ exit' = "cut"
    /\ UNCHANGED <<req, saved, restored, execs, res, errors, lines, ended, ender>>

CutSave ==
    /\ exit = "cut" /\ ~saved /\ ~ended
    /\ saved' = TRUE
    /\ UNCHANGED <<req, exit, restored, execs, res, errors, lines, ended, ender>>

CutRestore ==
    /\ exit = "cut" /\ ~restored /\ ~ended
    /\ (saved \/ Bug = "cut_exec_before_save")
    /\ restored' = TRUE
    /\ UNCHANGED <<req, exit, saved, execs, res, errors, lines, ended, ender>>

\* The cut ends fx after its save and the tty restore. Design "a" execs a committed request here.
CutEnd ==
    /\ exit = "cut" /\ restored /\ (saved \/ Bug = "cut_exec_before_save")
    /\ ~ended
    /\ ended' = TRUE
    /\ ender' = "cut"
    /\ IF CutRelaunches THEN (\E r \in {"ok", "failed"} : Attempt(r)) ELSE NoRelaunch
    /\ UNCHANGED <<req, exit, saved, restored>>

\* A close signal that wins before the deadline ends fx in one closer step: save, tty restore, end.
\* It never execs, so no request is lost to a race with main's steps.
SignalEnd ==
    /\ exit \in {"idle", "running", "claimed"} /\ ~ended
    /\ exit' = "signal"
    /\ saved' = TRUE
    /\ restored' = TRUE
    /\ ended' = TRUE
    /\ ender' = "signal"
    /\ IF SignalRelaunches THEN (\E r \in {"ok", "failed"} : Attempt(r)) ELSE NoRelaunch
    /\ UNCHANGED req

Done == ended /\ UNCHANGED vars

Next ==
    \/ Commit \/ Cancel \/ KeyExit
    \/ MainFinish \/ MainSave \/ MainRestore \/ MainEnd
    \/ Cut \/ CutSave \/ CutRestore \/ CutEnd
    \/ SignalEnd
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules. Each one is an invariant that the configs name.                  *)

ExecOnce == execs <= 1

ExecOnlyCommitted == execs > 0 => req = "committed"

ExecAfterTeardown == execs > 0 => (saved /\ restored)

RelaunchOnce ==
    (ended /\ ender \in {"main", "cut"} /\ req = "committed") => execs = 1

SignalNoRelaunch == ender = "signal" => execs = 0

ResumeOnce == lines <= 1

FailureReported == res = "failed" => (errors = 1 /\ lines = 1)

\* Witnesses: each must be violated, which shows that the cut's exec and its failed exec are reachable.
CutNeverExecs == ~(ender = "cut" /\ execs > 0)

CutNeverFails == ~(ender = "cut" /\ res = "failed")

=============================================================================
