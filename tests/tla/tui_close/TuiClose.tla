------------------------------ MODULE TuiClose ------------------------------
(***************************************************************************)
(* How the interactive TUI ends when an outside signal reaches it.        *)
(*                                                                         *)
(* The TUI turns the terminal into raw mode and draws on the alternate     *)
(* screen. Ending it must give back both: the screen modes (alternate      *)
(* screen, mouse, bracketed paste) and the tty mode the shell found        *)
(* (raw mode turns off canonical input, echo, and ISIG). In raw mode a     *)
(* Ctrl-C is a key, so an outside SIGINT is the only INT that arrives.     *)
(*                                                                         *)
(* Design "current" (src/core/app/app_lifecycle.zig) installs a close      *)
(* handler for SIGTERM and SIGHUP after raw mode turns on. The close       *)
(* writes the screen modes and re-raises. It never restores the tty mode.  *)
(* SIGINT keeps its default action: no handler, no save, no restore.       *)
(*                                                                         *)
(* Design "a": SIGINT joins the closer. The handlers are installed before  *)
(* raw mode, after the found tty mode is saved. The closer restores the    *)
(* saved tty mode before it re-raises. The normal shutdown's guard holds   *)
(* SIGINT ignored, and the shutdown's uninstall never restores SIGINT.     *)
(*                                                                         *)
(* Design "b": while the event loop runs, SIGINT is a graceful exit        *)
(* request. The loop reads the request and runs the normal shutdown, which *)
(* saves the request in flight clean before it cancels the turn. Outside   *)
(* the loop, and on a second SIGINT before the loop has begun the shutdown, *)
(* SIGINT is the closer. TERM and HUP close as in design "a".              *)
(*                                                                         *)
(* Design "a" is the key exit before design "c":                          *)
(* `App.shutdownForProcessExit` released the terminal, ignored SIGINT,    *)
(* joined the main worker with no deadline (in Persist), and only then    *)
(* claimed the end of fx (`closer.claimExit`). The configs of designs "a" *)
(* and "b" leave the clock off, so their state graphs stay as they were;  *)
(* current-unbounded-join.cfg turns it on for design "a" (Timed), and the *)
(* join can then outlast any bound.                                       *)
(*                                                                         *)
(* Design "c": every exit by fx itself takes one bounded path. Handlers,  *)
(* raw mode, and close signals before the exit are as in design "a". A    *)
(* key exit, /quit, a run error, an idle hang-up, or an upgrade relaunch  *)
(* (KeyExit) claims the end of fx as `exit_running` (`closer.beginExit`)  *)
(* and sets the deadline, Deadline after its start. When a close signal   *)
(* came first, KeyExit holds and the closer ends fx                       *)
(* (tests/tla/recovery/HeadlessClose.tla OneEnd). The main thread then    *)
(* releases the terminal, waits for the cancelled turn's worker to end    *)
(* (a wait, not a join), commits finished turns, closes the sessions      *)
(* (with fsync, which can block past every bound), and waits for the     *)
(* revocations, a key save, and SessionEnd hooks. Each wait ends at the   *)
(* handover (`closer.exitHandoverMs`). A worker still running there makes *)
(* main cut the exit (`closer.cutExit`): main never writes the sessions   *)
(* after that. Otherwise main ends fx in three steps (`closer.finishExit`): *)
(* FinishStart takes the end (`exit_running` to `exit_finishing`), and a  *)
(* close signal from then on changes nothing; MainSave runs saveAndStop;  *)
(* Claimed stores `exit_claimed`, after which a close signal ends fx at   *)
(* once by the host's Finish; MainEnd ends fx with status 0. The closer   *)
(* thread is the watchdog: at CutTime, or on a SIGTERM, SIGHUP, or SIGINT *)
(* during the exit (the terminal is back in cooked mode, so a third       *)
(* Ctrl+C is a SIGINT), it cuts the exit, runs saveAndStop, gives the tty *)
(* back if main had not, and ends fx: status 0 for a deadline cut, the    *)
(* signal for a signal's cut. From the cut on, main holds at its next     *)
(* step (tests/tla/recovery/HeadlessClose.tla NoStepAfterClose). Every    *)
(* save and stop, main's or the cut's, ends by the deadline: its lock     *)
(* waits and its stop take `close_latch.waitWithin`. saveAndStop saves a  *)
(* request in flight clean, marks each open turn of an open session       *)
(* closed, and stops each child by its kind                               *)
(* (tests/tla/recovery/HeadlessClose.tla CloseResumes, StopsByKind,       *)
(* ChildrenStopped).                                                      *)
(*                                                                         *)
(* Time is in ticks of 250 ms, as in the code: Deadline is 5 (1250 ms),   *)
(* when every wait ends, Handover is 3 (deadline - 500), and CutTime is 4 *)
(* (deadline - 250). The budget of 2000 ms keeps 750 ms after Deadline    *)
(* for what this model leaves out: a closer that a loaded machine wakes   *)
(* late, the servers' grace and the stop's floor, the last words, and the *)
(* process's own end.                                                      *)
(* A close signal with no exit running sets its own deadline in the code  *)
(* (now + 2000); this model leaves that close untimed, as for designs "a" *)
(* and "b": HeadlessClose.tla checks the close itself.                    *)
(*                                                                         *)
(* Process phases:                                                         *)
(* - "setup": before the handlers and raw mode are both in place.         *)
(* - "run": the event loop: idle, a turn running, the alternate screen.   *)
(* - "shut": the normal shutdown, guarded (SIGINT ignored) from its start. *)
(* - "errshut": the error or hang-up shutdown: no guard.                  *)
(* - "exit": design "c"'s bounded exit.                                   *)
(* - "ended": the process is gone.                                        *)
(*                                                                         *)
(* A close signal ends the process in one of two ways. The closer runs as  *)
(* one step (Ideal, or the closer thread did not start: the in-handler     *)
(* fallback), or in two steps (CloseStart, CloseFinish) with the main      *)
(* thread free to act between them. A second close signal while the closer *)
(* runs is absorbed (the compare-and-swap in closeSignalHandler). A signal  *)
(* whose default action applies ends the process with nothing restored.    *)
(*                                                                         *)
(* Rules, each an invariant:                                               *)
(* - TtyRestored: after a close signal ends fx, the tty mode and the       *)
(*   screen are the ones fx found at startup.                              *)
(* - NormalTtyRestored: after a normal or error exit, the tty mode is the  *)
(*   found one (today's releaseTerminal does this).                        *)
(* - CloseSavesRequest: a request in flight at a close, or at a graceful   *)
(*   SIGINT exit, is saved as a clean close. Resume.tla NoFalseCrash       *)
(*   says the same for a close: a close is not a crash.                    *)
(* - ShutdownNotCut: a SIGINT during the normal shutdown does not end fx   *)
(*   before the shutdown finishes (GracefulExitSigintGuard). Designs       *)
(*   "current", "a", and "b" only: in design "c" a SIGINT cuts the exit.   *)
(* - CutSaves: design "c"'s cut runs saveAndStop before it ends fx.        *)
(* - OneCloser: two close signals at once run the close steps once, and   *)
(*   only one of main and the closer takes the end of the exit.           *)
(* - ExitWithinBudget: from KeyExit, fx has ended by the deadline; no     *)
(*   state has the clock past it with fx alive.                           *)
(* - SessionResumable: once fx ended after a KeyExit, no turn is left     *)
(*   open and unmarked, none is cancelled, and a request still in flight  *)
(*   is saved clean. Each turn is committed or marked closed, so the next *)
(*   launch resumes it (tests/tla/recovery/HeadlessClose.tla CloseResumes).*)
(* - ChildrenStopped: once fx ended after a KeyExit, no child it started  *)
(*   still runs (tests/tla/recovery/HeadlessClose.tla ChildrenStopped).   *)
(* - LineClean: the line "Stopping fx" that a slow exit shows where the    *)
(*   footer was is never written after the last words, and no end leaves  *)
(*   it on the screen: every end erases it before its last words.         *)
(* - LastWords: once fx ended after its exit began, it said the exit's     *)
(*   last words in full, the resume line of the instance the person quit  *)
(*   from included, on every end: main's own, a cut, a close signal after *)
(*   the claim, and a close fx starts on its own thread.                  *)
(*                                                                         *)
(* The last words are a fact of the exit's start. Main lifts the resume   *)
(* request from the screen that holds it (main, a subagent's, or another  *)
(* instance's) to its instance, counts the prompts it drops, and keeps    *)
(* both lines (MainKeep) before it begins the exit (MainBegin), so no cut *)
(* can come before them (`app_lifecycle.beginExit`). A host that never    *)
(* begins its exit (MainSkipBegin) still ends through `closer.finishExit`, *)
(* which takes `exit_finishing` from `open` too. A close that fx starts on *)
(* its own thread (`closer.claimClose`, ClaimClose) takes the end as      *)
(* `close_taken`, and from then on main holds and the closer steps aside. *)
(*                                                                         *)
(* Bug plants one defect in a design. Each config names the one rule that  *)
(* must catch it. Ideal runs the closer as one step and never blocks the   *)
(* loop; with Ideal FALSE the closer's steps interleave, and the loop may  *)
(* be blocked (design b). Resume.tla and Recovery.tla model the request    *)
(* across processes; this model stops at the process's own tty, screen,   *)
(* handlers, and phases, which neither of them models.                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Design,   \* "current", "a", "b", or "c"
    Bug,      \* "none", or one defect planted in the design
    Ideal     \* TRUE: the closer is one step and the loop never blocks

Designs == {"current", "a", "b", "c"}
\* Design "c"'s defects: no_deadline (the watchdog has no deadline),
\* cut_skips_save (the cut ends fx without saveAndStop), two_enders (main's
\* FinishStart and the cut do not exclude each other), main_gives_up (main
\* goes on without the worker at the handover and closes its session with
\* the turn open), late_signal_ends (a close signal during main's save
\* ends fx at once, as closer.handler did before `exit_finishing`), and
\* no_closer (the closer thread did not start, a known limit).
\* The last words' defects: begin_before_words (the exit begins before main
\* keeps its last words, as before this model had them), main_only_intent
\* (the resume line is read from main alone, before the lift),
\* close_during_exit (the closer cuts an exit that a close on its own thread
\* took, as when `close_taken` was a signal's number), and
\* finish_claims_first (finishExit from `open` claims the end before its save).
\* The stopping line's defects: line_after_words (the closer's timer writes
\* the line without the check that the last words were taken, so it can land
\* after the resume line) and end_keeps_line (an end writes its last words
\* without erasing the line).
Bugs == {"none", "no_tty", "int_uninstall", "no_once", "cancel", "no_guard", "early_uninstall", "minimal_handler",
         "no_deadline", "cut_skips_save", "two_enders", "main_gives_up", "late_signal_ends", "no_closer",
         "begin_before_words", "main_only_intent", "close_during_exit", "finish_claims_first",
         "line_after_words", "end_keeps_line"}

ASSUME Design \in Designs /\ Bug \in Bugs /\ Ideal \in BOOLEAN

Sigs == {"INT", "TERM", "HUP"}

VARIABLES
    phase,       \* "setup", "run", "shut", "errshut", "ended"
    setup,       \* "pre", "raw_only", "hand_only", "ready"
    closerUp,    \* the closer thread started; FALSE: the in-handler fallback
    handled,     \* TERM and HUP run the closer (their handler is installed)
    intDisp,     \* SIGINT's disposition: "default", "ign", "closer", "graceful"
    tty,         \* "cooked" or "raw"
    screen,      \* "normal" or "alt"
    req,         \* "none" or "running": a model request in flight
    rec,         \* "none" or "clean": the request's saved record
    closing,     \* the closer has started and has not finished
    closeRuns,   \* closer runs started in this process
    closeSig,    \* the signal the closer runs for
    stage,       \* shutdown stage: "none", "release", "release_modes", "release_tty", "persist", "release_uninst", "done"
    minimal,     \* planted defect minimal_handler: TERM/HUP restore tty/screen without saving the request
    exitWanted,  \* design b: a graceful SIGINT waits for the loop
    loopBlocked, \* design b: the loop cannot take the request now
    endCause,    \* "none", "signal", "graceful_sig", "user", "error"
    sigWithReq,  \* a request was in flight when the exit saved or ended
    cut,         \* a SIGINT ended fx while the normal shutdown was running
    \* The timed exit (design "c", and design "a" under Timed). Each keeps
    \* its initial value in every other config.
    clock,       \* ticks of 250 ms since KeyExit
    exitOn,      \* a timed KeyExit began
    claim,       \* design c's end of fx: "free", "running" (exit_running),
                 \* "finishing" (exit_finishing), "claimed" (exit_claimed),
                 \* "cut" (deadline_cut, or the signal that cut the exit),
                 \* "close" (close_taken: a close on its own thread)
    enders,      \* which of "main", "closer", and "close" took the end
    worker,      \* the turn's worker at the exit: "none", "running", "ended"
    turn,        \* the turn in the log: "none", "open", "committed",
                 \* "marked" (closed by saveAndStop), "cancelled"
    kids,        \* a child fx started, such as a terminal's command:
                 \* "none", "running", "stopped" (by its kind), "ended"
    blocked,     \* main is in a call that ignores the deadline: the fsync
    saved,       \* saveAndStop ran
    sessOpen,    \* the turn's session is still open
    cstage,      \* the cut's steps: "none", "save", "end"
    \* The last words (design "c").
    inExit,      \* main's exit started (KeyExit), begun or not
    holder,      \* the screen the person quit from: "none", "main", or
                 \* "other" (a subagent's, or another instance's)
    words,       \* the last words main kept: "none", "full", or
                 \* "no_resume" (without the resume line)
    said,        \* what fx said as it ended: "none", "full", "no_resume",
                 \* or "nothing"
    hstage,      \* the steps of a close on its own thread: "none", "save", "end"
    line,        \* the line "Stopping fx" where the footer was: "none",
                 \* "firing" (the timer decided to write it), "shown",
                 \* "erased", or "late" (written after the last words)
    taken        \* an end took the last words (`app_lifecycle.takeExitLines`)

lastVars == <<inExit, holder, words, said, hstage, line, taken>>

exitVars == <<clock, exitOn, claim, enders, worker, turn, kids, blocked,
              saved, sessOpen, cstage, lastVars>>

\* What no step of design c's exit changes.
fixed == <<setup, closerUp, handled, intDisp, closing, closeRuns, minimal,
           exitWanted, loopBlocked, sigWithReq, cut>>

vars == <<phase, setup, closerUp, handled, intDisp, tty, screen, req, rec,
          closing, closeRuns, closeSig, stage, minimal, exitWanted, loopBlocked,
          endCause, sigWithReq, cut, exitVars>>

-----------------------------------------------------------------------------
(* Definitions.                                                            *)

Alive == phase \in {"setup", "run", "shut", "errshut", "exit"}

\* Whether the closer restores the found tty mode before it re-raises.
RestoresTty == Design \in {"a", "b", "c"} /\ Bug # "no_tty"

\* Whether the exit runs on a clock. current-unbounded-join.cfg replaces it
\* with TimedOn to put design "a"'s key exit on the clock.
Timed == Design = "c"
TimedOn == TRUE

\* closer.zig in ticks of 250 ms: the waits' end (`waitsEndFrom`,
\* exit_budget_ms less after_waits_reserve_ms), the handover
\* (exit_steps_reserve_ms before it), and the watchdog's cut
\* (save_and_stop_reserve_ms before it).
Deadline == 5
Handover == 3
CutTime == 4
\* The grace after which a still-running exit shows its line
\* (`wait.wait_grace_ms`, 300 ms): the first tick at or after it.
LineTime == 2
MaxClock == Deadline + 1

\* Main waits on another thread, a hook, or a revocation: each wait ends
\* at the handover.
MainWaits ==
    \/ stage = "c_wait" /\ worker = "running"
    \/ stage \in {"c_auth", "c_hooks"}

\* A timer is due, so time cannot pass until a step runs: main's waits at
\* the handover, the watchdog at CutTime, and every save and stop at the
\* deadline.
Due ==
    \/ claim = "running" /\ ~blocked /\ MainWaits /\ clock >= Handover
    \/ /\ claim = "running" /\ clock >= CutTime
       /\ closerUp /\ Bug # "no_deadline"
    \/ enders # {} /\ clock >= Deadline

\* What a SIGINT does now. A graceful request is only for the loop; the
\* loop's own shutdown ignores SIGINT through the guard.
IntDo ==
    IF phase = "run" /\ intDisp = "graceful" /\ ~exitWanted THEN "graceful"
    ELSE IF intDisp = "ign" THEN "ign"
    ELSE IF intDisp \in {"closer", "graceful"} THEN "closer"
    ELSE "default"

\* Whether a TERM, HUP, or SIGINT reaches the closer.
ClosesOn(s) ==
    \/ (s \in {"TERM", "HUP"} /\ handled)
    \/ (s = "INT" /\ IntDo = "closer")

\* Design c's exit took the end of fx: a close signal from here on cuts it or
\* changes nothing, and never closes fx as from the event loop. Before
\* `closer.beginExit` (stage "c_words" and "c_begin"), and in an exit that
\* never began, a close signal closes fx as it does from the event loop.
ExitVisible == phase = "exit" /\ claim # "free"

\* What an end says of the last words main kept (`writeExitLines`).
Say(w) == IF w = "none" THEN "nothing" ELSE w

\* What a close signal's end says: during main's exit, the words it kept;
\* outside it, nothing of an exit.
CloseSays == IF inExit /\ ~taken THEN Say(words) ELSE said

\* An end takes the last words, under the exit screen's lock: from then on
\* the timer writes no line, and the end erases a line that is shown before
\* its words (end_keeps_line skips the erase).
TakeWords ==
    /\ taken' = TRUE
    /\ line' = IF line = "shown" /\ Bug # "end_keeps_line" THEN "erased" ELSE line

-----------------------------------------------------------------------------
(* Initial state and types.                                                *)

Init ==
    /\ phase = "setup" /\ setup = "pre"
    /\ closerUp = FALSE /\ handled = FALSE
    /\ intDisp = "default"
    /\ tty = "cooked" /\ screen = "normal"
    /\ req = "none" /\ rec = "none"
    /\ closing = FALSE /\ closeRuns = 0 /\ closeSig = "none"
    /\ stage = "none" /\ minimal = FALSE
    /\ exitWanted = FALSE /\ loopBlocked = FALSE
    /\ endCause = "none" /\ sigWithReq = FALSE /\ cut = FALSE
    /\ clock = 0 /\ exitOn = FALSE /\ claim = "free" /\ enders = {}
    /\ worker = "none" /\ turn = "none" /\ kids = "none" /\ blocked = FALSE
    /\ saved = FALSE /\ sessOpen = TRUE /\ cstage = "none"
    /\ inExit = FALSE /\ holder = "none" /\ words = "none" /\ said = "none"
    /\ hstage = "none" /\ line = "none" /\ taken = FALSE

TypeOK ==
    /\ phase \in {"setup", "run", "shut", "errshut", "exit", "ended"}
    /\ setup \in {"pre", "raw_only", "hand_only", "ready"}
    /\ closerUp \in BOOLEAN /\ handled \in BOOLEAN
    /\ intDisp \in {"default", "ign", "closer", "graceful"}
    /\ tty \in {"cooked", "raw"} /\ screen \in {"normal", "alt"}
    /\ req \in {"none", "running"} /\ rec \in {"none", "clean"}
    /\ closing \in BOOLEAN /\ closeRuns \in 0..2
    /\ closeSig \in {"none", "INT", "TERM", "HUP"}
    /\ stage \in {"none", "release", "release_modes", "release_tty", "persist", "release_uninst", "done",
                  "c_words", "c_begin", "c_release", "c_wait", "c_commit", "c_close", "c_auth", "c_hooks",
                  "c_finish", "c_save", "c_claimed", "c_end", "c_said"}
    /\ minimal \in BOOLEAN
    /\ exitWanted \in BOOLEAN /\ loopBlocked \in BOOLEAN
    /\ endCause \in {"none", "signal", "graceful_sig", "user", "error", "cut"}
    /\ sigWithReq \in BOOLEAN /\ cut \in BOOLEAN
    /\ clock \in 0..MaxClock /\ exitOn \in BOOLEAN
    /\ claim \in {"free", "running", "finishing", "claimed", "cut", "close"}
    /\ enders \in SUBSET {"main", "closer", "close"}
    /\ worker \in {"none", "running", "ended"}
    /\ turn \in {"none", "open", "committed", "marked", "cancelled"}
    /\ kids \in {"none", "running", "stopped", "ended"}
    /\ blocked \in BOOLEAN
    /\ saved \in BOOLEAN /\ sessOpen \in BOOLEAN
    /\ cstage \in {"none", "save", "end"}
    /\ inExit \in BOOLEAN /\ holder \in {"none", "main", "other"}
    /\ words \in {"none", "full", "no_resume"}
    /\ said \in {"none", "full", "no_resume", "nothing"}
    /\ hstage \in {"none", "save", "end"}
    /\ line \in {"none", "firing", "shown", "erased", "late"} /\ taken \in BOOLEAN

-----------------------------------------------------------------------------
(* Startup. The current design runs raw mode before its handlers exist (the *)
(* window at app_lifecycle.zig:1014-1016). Designs a and b install first.  *)

\* Design a and b: the handlers and the found tty mode come before raw mode.
EarlyInstall ==
    /\ Design \in {"a", "b", "c"} /\ phase = "setup" /\ setup = "pre"
    /\ setup' = "hand_only"
    \* Design c's watchdog is the closer thread. Its start failing is the
    \* known limit no_closer.
    /\ closerUp' \in CASE Design # "c" -> BOOLEAN
                       [] Bug = "no_closer" -> {FALSE}
                       [] OTHER -> {TRUE}
    /\ handled' = TRUE
    /\ intDisp' = IF Design \in {"a", "c"} THEN "closer" ELSE "graceful"
    /\ UNCHANGED <<phase, tty, screen, req, rec, closing, closeRuns, closeSig,
                   stage, minimal, exitWanted, loopBlocked, endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

\* Raw mode on: current first, then (after its window) its handlers; a and b
\* after their handlers.
RawOn ==
    /\ phase = "setup" /\ tty = "cooked"
    /\ \/ /\ Design = "current" /\ setup = "pre"
          /\ setup' = "raw_only"
          /\ phase' = "setup"
       \/ /\ Design \in {"a", "b", "c"} /\ setup = "hand_only"
          /\ setup' = "ready"
          /\ phase' = "run"
    /\ tty' = "raw"
    /\ UNCHANGED <<closerUp, handled, intDisp, screen, req, rec, closing,
                   closeRuns, closeSig, stage, minimal, exitWanted, loopBlocked,
                   endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

\* Current design: its close handlers go in after raw mode.
CurrentInstall ==
    /\ Design = "current" /\ phase = "setup" /\ setup = "raw_only"
    /\ setup' = "ready"
    /\ phase' = "run"
    /\ closerUp' \in BOOLEAN
    /\ handled' = TRUE
    /\ UNCHANGED <<intDisp, tty, screen, req, rec, closing, closeRuns, closeSig,
                   stage, minimal, exitWanted, loopBlocked, endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

-----------------------------------------------------------------------------
(* The event loop: screens and requests.                                   *)

OpenAlt ==
    /\ phase = "run" /\ screen = "normal" /\ ~closing
    /\ screen' = "alt"
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, req, rec,
                   closing, closeRuns, closeSig, stage, minimal, exitWanted,
                   loopBlocked, endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

CloseAlt ==
    /\ phase = "run" /\ screen = "alt" /\ ~closing
    /\ screen' = "normal"
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, req, rec,
                   closing, closeRuns, closeSig, stage, minimal, exitWanted,
                   loopBlocked, endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

StartReq ==
    /\ phase = "run" /\ req = "none" /\ ~closing
    /\ req' = "running"
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, screen, rec,
                   closing, closeRuns, closeSig, stage, minimal, exitWanted,
                   loopBlocked, endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

FinishReq ==
    /\ phase = "run" /\ req = "running"
    /\ req' = "none" /\ rec' = "none"
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, screen,
                   closing, closeRuns, closeSig, stage, minimal, exitWanted,
                   loopBlocked, endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

\* The loop stops taking requests for a while (design b's graceful path
\* waits for it). Only in the non-ideal runs.
Block ==
    /\ ~Ideal /\ phase = "run" /\ ~loopBlocked
    /\ loopBlocked' = TRUE
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, screen, req,
                   rec, closing, closeRuns, closeSig, stage, minimal, exitWanted,
                   endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

Unblock ==
    /\ ~Ideal /\ loopBlocked
    /\ loopBlocked' = FALSE
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, screen, req,
                   rec, closing, closeRuns, closeSig, stage, minimal, exitWanted,
                   endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

-----------------------------------------------------------------------------
(* Signals. Each one takes its route from SIGINT's disposition and the     *)
(* handler table.                                                          *)

\* No handler: the signal kills fx at once. Nothing is restored, saved, or
\* ended cleanly. With minimal_handler (Design B), TERM/HUP restore tty/screen
\* in the shutdown window without saving an active request.
SigKill(s) ==
    /\ Alive /\ ~closing
    /\ \/ (s = "INT" /\ IntDo = "default")
       \/ (s \in {"TERM", "HUP"} /\ ~handled)
    /\ phase' = "ended"
    /\ endCause' = "signal"
    /\ sigWithReq' = (req = "running")
    /\ cut' = (cut \/ (s = "INT" /\ phase = "shut"))
    /\ tty' = IF s \in {"TERM", "HUP"} /\ minimal THEN "cooked" ELSE tty
    /\ screen' = IF s \in {"TERM", "HUP"} /\ minimal THEN "normal" ELSE screen
    /\ UNCHANGED <<setup, closerUp, handled, intDisp, req, rec,
                   closing, closeRuns, closeSig, stage, minimal, exitWanted, loopBlocked>>
    /\ UNCHANGED exitVars

\* The closer as one step: the in-handler fallback, or Ideal.
CloseNow(s) ==
    /\ Alive /\ ~closing /\ closeRuns < 2
    /\ ClosesOn(s)
    /\ (Ideal \/ ~closerUp)
    \* In design c's exit the closer thread cuts instead (SignalCut).
    /\ (~ExitVisible \/ ~closerUp)
    /\ closeRuns' = closeRuns + 1
    /\ rec' = IF req = "running" THEN "clean" ELSE rec
    /\ sigWithReq' = (req = "running")
    /\ tty' = IF RestoresTty THEN "cooked" ELSE tty
    /\ screen' = "normal"
    /\ phase' = "ended"
    /\ endCause' = "signal"
    /\ closeSig' = s
    /\ cut' = (cut \/ (s = "INT" /\ phase = "shut"))
    \* The close stops every child (`closer.saveAndStop`; without the closer
    \* thread, the handler's `process_group.killLive`).
    /\ kids' = IF kids = "running" THEN "stopped" ELSE kids
    /\ said' = CloseSays
    /\ TakeWords
    /\ UNCHANGED <<setup, closerUp, handled, intDisp, req, closing, stage,
                   minimal, exitWanted, loopBlocked>>
    /\ UNCHANGED <<clock, exitOn, claim, enders, worker, turn, blocked, saved,
                   sessOpen, cstage, inExit, holder, words, hstage>>

\* The closer's first step, with the thread running: the main thread may act
\* until CloseFinish. A second close signal is absorbed while it runs, except
\* in the planted defect no_once.
CloseStart(s) ==
    /\ Alive /\ ClosesOn(s) /\ ~Ideal /\ closerUp /\ closeRuns < 2
    /\ ~ExitVisible
    /\ (~closing \/ Bug = "no_once")
    /\ closing' = TRUE
    /\ closeRuns' = closeRuns + 1
    /\ closeSig' = s
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, screen, req,
                   rec, stage, minimal, exitWanted, loopBlocked, endCause, sigWithReq,
                   cut>>
    /\ UNCHANGED exitVars

CloseFinish ==
    /\ closing
    /\ closing' = FALSE
    /\ rec' = IF req = "running" THEN "clean" ELSE rec
    /\ sigWithReq' = (req = "running")
    /\ tty' = IF RestoresTty THEN "cooked" ELSE tty
    /\ screen' = "normal"
    /\ phase' = "ended"
    /\ endCause' = "signal"
    /\ cut' = (cut \/ (closeSig = "INT" /\ phase = "shut"))
    /\ kids' = IF kids = "running" THEN "stopped" ELSE kids
    /\ said' = CloseSays
    /\ TakeWords
    /\ UNCHANGED <<setup, closerUp, handled, intDisp, req, closeRuns, closeSig,
                   stage, minimal, exitWanted, loopBlocked>>
    /\ UNCHANGED <<clock, exitOn, claim, enders, worker, turn, blocked, saved,
                   sessOpen, cstage, inExit, holder, words, hstage>>

\* Design b: a graceful SIGINT while the loop runs asks it to exit. A second
\* SIGINT before the loop acts takes the closer route (IntDo).
GracefulInt ==
    /\ phase = "run" /\ intDisp = "graceful" /\ ~exitWanted /\ ~closing
    /\ exitWanted' = TRUE
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, screen, req,
                   rec, closing, closeRuns, closeSig, stage, minimal, loopBlocked,
                   endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

\* The loop reads the request, saves the request in flight clean (except the
\* planted defect cancel), and starts the normal shutdown with the guard on.
LoopExit ==
    /\ phase = "run" /\ exitWanted /\ ~loopBlocked /\ ~closing
    /\ exitWanted' = FALSE
    /\ phase' = "shut" /\ stage' = "release"
    /\ intDisp' = IF Bug = "no_guard" THEN intDisp ELSE "ign"
    /\ endCause' = "graceful_sig"
    /\ sigWithReq' = (req = "running")
    /\ rec' = IF req = "running" /\ Bug # "cancel" THEN "clean" ELSE rec
    /\ req' = "none"
    /\ UNCHANGED <<setup, closerUp, handled, tty, screen, closing, closeRuns,
                   closeSig, minimal, loopBlocked, cut>>
    /\ UNCHANGED exitVars

-----------------------------------------------------------------------------
(* Exits by the program itself.                                            *)

\* The user quits (/exit or double Ctrl-C). A running request stays active
\* until shutdownForProcessExit finishes persistence (main.zig:1003-1049).
\* Under Timed, the exit starts the clock, and the turn in flight stays open
\* until Persist joins its worker.
ExitUser ==
    /\ Design # "c" /\ phase = "run" /\ ~closing /\ ~exitWanted
    /\ phase' = "shut" /\ stage' = "release"
    /\ intDisp' = IF Bug = "no_guard" THEN intDisp ELSE "ign"
    /\ endCause' = "user"
    /\ exitOn' = Timed
    /\ worker' = IF Timed /\ req = "running" THEN "running" ELSE worker
    /\ turn' = IF Timed /\ req = "running" THEN "open" ELSE turn
    /\ UNCHANGED <<setup, closerUp, handled, tty, screen, req, rec, closing,
                   closeRuns, closeSig, minimal, exitWanted, loopBlocked, sigWithReq,
                   cut>>
    /\ UNCHANGED <<clock, claim, enders, kids, blocked, saved, sessOpen, cstage, lastVars>>

\* The run fails. The shutdown after it has no SIGINT guard.
RunError ==
    /\ Design # "c" /\ phase = "run" /\ ~closing
    /\ phase' = "errshut" /\ stage' = "release"
    /\ endCause' = "error"
    /\ req' = "none"
    /\ UNCHANGED <<setup, closerUp, handled, intDisp, tty, screen, rec, closing,
                   closeRuns, closeSig, minimal, exitWanted, loopBlocked, sigWithReq,
                   cut>>
    /\ UNCHANGED exitVars

\* Step 1 of releaseTerminal (leaveAlternateScreens).
ReleaseAlt ==
    /\ phase \in {"shut", "errshut"} /\ stage = "release" /\ ~closing
    /\ screen' = "normal"
    /\ stage' = "release_modes"
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, req, rec,
                   closing, closeRuns, closeSig, minimal, exitWanted, loopBlocked,
                   endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

\* Current code & planted defects (early_uninstall, minimal_handler) remove the
\* close handlers BEFORE disableRawMode turns raw mode off.
UninstallBeforeRaw ==
    /\ phase \in {"shut", "errshut"} /\ stage = "release_modes" /\ ~closing
    /\ (Design = "current" \/ Bug \in {"early_uninstall", "minimal_handler"})
    /\ handled' = FALSE
    /\ minimal' = (Bug = "minimal_handler")
    /\ intDisp' = IF Bug = "int_uninstall" /\ Design = "a" THEN "default" ELSE intDisp
    /\ stage' = "release_tty"
    /\ UNCHANGED <<phase, setup, closerUp, tty, screen, req, rec, closing,
                   closeRuns, closeSig, exitWanted, loopBlocked, endCause,
                   sigWithReq, cut>>
    /\ UNCHANGED exitVars

\* normalExitRestoreSequence + disableRawMode: restores cooked tty.
DisableRaw ==
    /\ phase \in {"shut", "errshut"} /\ ~closing
    /\ \/ (stage = "release_tty" /\ (Design = "current" \/ Bug \in {"early_uninstall", "minimal_handler"}))
       \/ (stage = "release_modes" /\ Design \in {"a", "b"} /\ Bug \notin {"early_uninstall", "minimal_handler"})
    /\ tty' = "cooked"
    /\ minimal' = FALSE
    /\ stage' = "persist"
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, screen, req, rec,
                   closing, closeRuns, closeSig, exitWanted, loopBlocked,
                   endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

\* Persist (shutdownForProcessExit): finishes stopping/settling any active
\* request; user /exit cancels it once Persist finishes, whereas a TERM/HUP
\* arriving before Persist saved it via closerMain (CloseSavesRequest).
\* Under Timed it first joins the turn's worker, with no deadline, as
\* `shutdownForProcessExit` did before design c.
Persist ==
    /\ phase \in {"shut", "errshut"} /\ stage = "persist" /\ ~closing
    /\ worker # "running"
    /\ req' = "none"
    /\ stage' = IF Design \in {"a", "b"} /\ Bug \notin {"early_uninstall", "minimal_handler"}
                THEN "release_uninst" ELSE "done"
    /\ turn' = IF turn = "open" THEN "committed" ELSE turn
    /\ UNCHANGED <<phase, setup, closerUp, handled, intDisp, tty, screen, rec,
                   closing, closeRuns, closeSig, minimal, exitWanted, loopBlocked,
                   endCause, sigWithReq, cut>>
    /\ UNCHANGED <<clock, exitOn, claim, enders, worker, kids, blocked, saved, sessOpen, cstage, lastVars>>

\* Design a & b: uninstall close handlers AFTER tty is cooked and persistence finished.
UninstallAfterPersist ==
    /\ phase \in {"shut", "errshut"} /\ stage = "release_uninst" /\ ~closing
    /\ handled' = FALSE
    /\ intDisp' = IF Bug = "int_uninstall" /\ Design = "a" THEN "default" ELSE intDisp
    /\ stage' = "done"
    /\ UNCHANGED <<phase, setup, closerUp, tty, screen, req, rec, closing,
                   closeRuns, closeSig, minimal, exitWanted, loopBlocked,
                   endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

Finish ==
    /\ phase \in {"shut", "errshut"} /\ stage = "done" /\ ~closing
    /\ phase' = "ended"
    /\ UNCHANGED <<setup, closerUp, handled, intDisp, tty, screen, req, rec,
                   closing, closeRuns, closeSig, stage, minimal, exitWanted,
                   loopBlocked, endCause, sigWithReq, cut>>
    /\ UNCHANGED exitVars

-----------------------------------------------------------------------------
(* Design c: the one bounded exit.                                         *)

\* A key exit, /quit, an upgrade relaunch ("user"), a run error, or an idle
\* hang-up ("error") starts main's exit. A close signal that came first holds
\* it (~closing): the closer ends fx. A child may run: a hook, a command, a
\* server, a subagent's tool. The person quit from main's screen or from
\* another one: a subagent's, or another instance's. Main first keeps the last
\* words (MainKeep), then begins the exit (MainBegin). begin_before_words
\* plants the old order: the exit begins here, before the words are kept.
KeyExit(cause) ==
    /\ Design = "c" /\ phase = "run" /\ ~closing /\ claim = "free"
    /\ phase' = "exit" /\ stage' = "c_words"
    /\ endCause' = cause
    /\ IF Bug = "begin_before_words"
       THEN claim' = "running" /\ exitOn' = TRUE /\ clock' = 0
       ELSE UNCHANGED <<claim, exitOn, clock>>
    /\ worker' = IF req = "running" THEN "running" ELSE "none"
    /\ turn' = IF req = "running" THEN "open" ELSE "none"
    /\ kids' \in {"none", "running"}
    /\ inExit' = TRUE
    /\ holder' \in {"main", "other"}
    /\ UNCHANGED <<fixed, tty, screen, req, rec, closeSig, enders, blocked,
                   saved, sessOpen, cstage, words, said, hstage, line, taken>>

\* Main lifts the resume request to the instance that holds it, counts the
\* prompts it drops, and keeps both lines for every end of the exit
\* (`AgentsAppRuntime.liftResumeIntent`, `app_lifecycle.beginExit`).
\* main_only_intent plants a main that reads main's own request alone. Under
\* begin_before_words the exit already runs, and a cut may come first.
MainKeep ==
    /\ Design = "c" /\ phase = "exit" /\ stage = "c_words" /\ ~blocked
    /\ \/ claim = "free" /\ ~closing
       \/ claim = "running"
    /\ words' = IF Bug = "main_only_intent" /\ holder = "other" THEN "no_resume" ELSE "full"
    /\ stage' = IF Bug = "begin_before_words" THEN "c_release" ELSE "c_begin"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   clock, exitOn, claim, enders, worker, turn, kids, blocked,
                   saved, sessOpen, cstage, inExit, holder, said, hstage, line,
                   taken>>

\* `closer.beginExit` claims the end of fx as `exit_running` and starts the
\* deadline. When a close came first, main holds and that close ends fx.
MainBegin ==
    /\ Design = "c" /\ phase = "exit" /\ stage = "c_begin" /\ ~blocked
    /\ claim = "free" /\ ~closing
    /\ claim' = "running" /\ exitOn' = TRUE /\ clock' = 0
    /\ stage' = "c_release"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   enders, worker, turn, kids, blocked, saved, sessOpen, cstage,
                   lastVars>>

\* A host that never begins its exit, such as one with no closer thread, ends
\* it through `closer.finishExit` alone, from `open`, with no deadline.
MainSkipBegin ==
    /\ Design = "c" /\ phase = "exit" /\ stage = "c_begin" /\ ~blocked
    /\ claim = "free" /\ ~closing
    /\ stage' = "c_release"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   exitVars>>

\* Main takes its next graceful step only while the exit is its own: from
\* the cut on it holds (tests/tla/recovery/HeadlessClose.tla NoStepAfterClose).
\* An exit that never began is main's own until a close signal comes.
MainFree ==
    /\ Design = "c" /\ phase = "exit" /\ ~blocked
    /\ stage \notin {"c_words", "c_begin"}
    /\ \/ claim = "running"
       \/ claim = "free" /\ ~exitOn /\ ~closing

MainRelease ==
    /\ MainFree /\ stage = "c_release"
    /\ tty' = "cooked" /\ screen' = "normal" /\ stage' = "c_wait"
    /\ UNCHANGED <<fixed, phase, req, rec, closeSig, endCause, exitVars>>

\* Main waits for the cancelled turn's worker to end; it never joins it.
\* main_gives_up plants a main that goes on without it at the handover.
MainWait ==
    /\ MainFree /\ stage = "c_wait"
    /\ \/ worker # "running"
       \/ Bug = "main_gives_up" /\ clock >= Handover
    /\ stage' = "c_commit"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   exitVars>>

\* The worker is still running at the handover: main cuts the exit
\* (`closer.cutExit`, deadline_cut) and never writes the sessions. The
\* closer saves, stops, and ends fx; without a closer thread main does both
\* itself.
MainCutExit ==
    /\ MainFree /\ claim = "running" /\ stage = "c_wait" /\ Bug # "main_gives_up"
    /\ worker = "running" /\ clock >= Handover
    /\ claim' = "cut" /\ cstage' = "save"
    /\ enders' = enders \cup {IF closerUp THEN "closer" ELSE "main"}
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, stage,
                   endCause, clock, exitOn, worker, turn, kids, blocked,
                   saved, sessOpen, lastVars>>

\* Main commits the turn its worker ended.
MainCommit ==
    /\ MainFree /\ stage = "c_commit"
    /\ turn' = IF turn = "open" /\ worker = "ended" THEN "committed" ELSE turn
    /\ stage' = "c_close"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   clock, exitOn, claim, enders, worker, kids, blocked, saved,
                   sessOpen, cstage, lastVars>>

\* Main closes the sessions, with fsync.
MainClose ==
    /\ MainFree /\ stage = "c_close"
    /\ sessOpen' = FALSE /\ stage' = "c_auth"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   clock, exitOn, claim, enders, worker, turn, kids, blocked,
                   saved, cstage, lastVars>>

\* The fsync is the one call the deadline cannot cut short.
MainBlock ==
    /\ MainFree /\ stage = "c_close"
    /\ blocked' = TRUE
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, stage,
                   endCause, clock, exitOn, claim, enders, worker, turn, kids,
                   saved, sessOpen, cstage, lastVars>>

MainUnblock ==
    /\ Design = "c" /\ phase = "exit" /\ blocked
    /\ blocked' = FALSE
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, stage,
                   endCause, clock, exitOn, claim, enders, worker, turn, kids,
                   saved, sessOpen, cstage, lastVars>>

\* The revocations and a key save, then the SessionEnd hooks: each wait
\* ends at the handover.
MainAuth ==
    /\ MainFree /\ stage = "c_auth"
    /\ stage' = "c_hooks"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   exitVars>>

MainHooks ==
    /\ MainFree /\ stage = "c_hooks"
    /\ stage' = "c_finish"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   exitVars>>

\* `closer.finishExit` takes the end: exit_running, or open for an exit that
\* never began, to exit_finishing, so no close signal ends fx during its
\* save. After a cut it holds forever, except in the planted defect
\* two_enders. finish_claims_first plants the claim from open taken before
\* the save, as `claimExit` then `saveAndStop` did.
FinishStart ==
    /\ Design = "c" /\ phase = "exit" /\ ~blocked /\ stage = "c_finish"
    /\ \/ claim = "running"
       \/ claim = "free" /\ ~exitOn /\ ~closing
       \/ Bug = "two_enders" /\ claim = "cut"
    /\ claim' = CASE claim = "running" -> "finishing"
                  [] claim = "free" -> IF Bug = "finish_claims_first" THEN "claimed" ELSE "finishing"
                  [] OTHER -> claim
    /\ enders' = enders \cup {"main"}
    /\ stage' = "c_save"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   clock, exitOn, worker, turn, kids, blocked, saved, sessOpen,
                   cstage, lastVars>>

\* saveAndStop on main: closeActive, the marks (no-ops for closed sessions),
\* and process_group.stopEvery, each child stopped by its kind.
MainSave ==
    /\ Design = "c" /\ phase = "exit" /\ stage = "c_save"
    /\ rec' = IF req = "running" THEN "clean" ELSE rec
    /\ turn' = IF turn = "open" /\ sessOpen THEN "marked" ELSE turn
    /\ kids' = IF kids = "running" THEN "stopped" ELSE kids
    /\ saved' = TRUE /\ stage' = "c_claimed"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, closeSig, endCause, clock,
                   exitOn, claim, enders, worker, blocked, sessOpen, cstage,
                   lastVars>>

\* After the save: exit_claimed.
Claimed ==
    /\ Design = "c" /\ phase = "exit" /\ stage = "c_claimed"
    /\ claim' = IF claim = "finishing" THEN "claimed" ELSE claim
    /\ stage' = "c_end"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   clock, exitOn, enders, worker, turn, kids, blocked, saved,
                   sessOpen, cstage, lastVars>>

\* Main takes the last words and says its own: its close names the session
\* of the instance that holds the resume request. Then it still runs until
\* MainEnd, so a late timer can come between the two.
MainWords ==
    /\ Design = "c" /\ phase = "exit" /\ stage = "c_end"
    /\ stage' = "c_said"
    /\ said' = IF taken THEN said ELSE "full"
    /\ TakeWords
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, endCause,
                   clock, exitOn, claim, enders, worker, turn, kids, blocked,
                   saved, sessOpen, cstage, inExit, holder, words, hstage>>

\* Main ends fx with status 0.
MainEnd ==
    /\ Design = "c" /\ phase = "exit" /\ stage = "c_said"
    /\ phase' = "ended"
    /\ UNCHANGED <<fixed, tty, screen, req, rec, closeSig, stage, endCause,
                   clock, exitOn, claim, enders, worker, turn, kids, blocked,
                   saved, sessOpen, cstage, lastVars>>

\* The closer's timer, past the grace of a still-running exit whose terminal
\* is back. It runs only while the exit runs on main (`closer.exitStillRuns`):
\* a cut runs on the closer thread itself, and a close or a claimed exit
\* writes its words next. Its check and its write are two steps, so an end
\* can take the last words between them.
LineFire ==
    /\ Design = "c" /\ phase = "exit" /\ exitOn /\ closerUp /\ clock >= LineTime
    /\ tty = "cooked" /\ screen = "normal"
    /\ stage \notin {"c_words", "c_begin", "c_release"}
    /\ claim \in {"running", "finishing"} /\ cstage = "none" /\ line = "none"
    /\ line' = "firing"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, stage, endCause,
                   clock, exitOn, claim, enders, worker, turn, kids, blocked,
                   saved, sessOpen, cstage, inExit, holder, words, said, hstage,
                   taken>>

\* The write, under the exit screen's lock: the line only while no end took
\* the last words (`app_lifecycle.showStoppingLine`); line_after_words skips
\* that check and writes it after them.
LineWrite ==
    /\ Design = "c" /\ phase = "exit" /\ line = "firing"
    /\ line' = CASE ~taken -> "shown"
                  [] Bug = "line_after_words" -> "late"
                  [] OTHER -> "none"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, stage, endCause,
                   clock, exitOn, claim, enders, worker, turn, kids, blocked,
                   saved, sessOpen, cstage, inExit, holder, words, said, hstage,
                   taken>>

\* After exit_claimed a close signal ends fx at once by the host's Finish:
\* process_group.killLive, the restore (skipped, the terminal is given
\* back), the kept last words, and the signal again.
SignalAfterClaim(s) ==
    /\ Design = "c" /\ phase = "exit" /\ claim = "claimed" /\ ClosesOn(s)
    /\ phase' = "ended" /\ endCause' = "signal" /\ closeSig' = s
    /\ said' = IF taken THEN said ELSE Say(words)
    /\ TakeWords
    /\ UNCHANGED <<fixed, tty, screen, req, rec, stage, clock, exitOn, claim,
                   enders, worker, turn, kids, blocked, saved, sessOpen, cstage,
                   inExit, holder, words, hstage>>

\* late_signal_ends: a close signal during main's save ends fx at once, as
\* closer.handler did before exit_finishing. Its killLive kills a terminal's
\* launcher before the terminal's own stop, so the command runs on
\* (tests/tla/recovery/HeadlessClose.tla StopsByKind). In design c a signal
\* during exit_finishing is absorbed.
LateSignalEnds(s) ==
    /\ Bug = "late_signal_ends" /\ Design = "c" /\ phase = "exit"
    /\ claim = "finishing" /\ ClosesOn(s)
    /\ phase' = "ended" /\ endCause' = "signal" /\ closeSig' = s
    /\ said' = IF taken THEN said ELSE Say(words)
    /\ TakeWords
    /\ UNCHANGED <<fixed, tty, screen, req, rec, stage, clock, exitOn, claim,
                   enders, worker, turn, kids, blocked, saved, sessOpen, cstage,
                   inExit, holder, words, hstage>>

\* A close that fx starts on its own thread takes the end of fx
\* (`closer.claimClose`): a terminal that hangs up with a turn running, or the
\* end of `fx acp`'s input. During main's exit it takes `close_taken` from
\* open or exit_running; during exit_finishing it holds. From then on main
\* holds, and the closer steps aside.
ClaimClose ==
    /\ Design = "c" /\ phase = "exit" /\ hstage = "none"
    /\ \/ claim = "running"
       \/ claim = "free" /\ ~closing
    /\ claim' = "close" /\ enders' = enders \cup {"close"} /\ hstage' = "save"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, stage,
                   endCause, clock, exitOn, worker, turn, kids, blocked, saved,
                   sessOpen, cstage, inExit, holder, words, said, line, taken>>

\* That close's saveAndStop, on its own thread.
ClaimCloseSave ==
    /\ Design = "c" /\ phase = "exit" /\ hstage = "save"
    /\ rec' = IF req = "running" THEN "clean" ELSE rec
    /\ turn' = IF turn = "open" /\ sessOpen THEN "marked" ELSE turn
    /\ kids' = IF kids = "running" THEN "stopped" ELSE kids
    /\ saved' = TRUE /\ hstage' = "end"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, closeSig, stage, endCause,
                   clock, exitOn, claim, enders, worker, blocked, sessOpen,
                   cstage, inExit, holder, words, said, line, taken>>

\* It ends fx by SIGHUP: the restore, if main had not given the terminal
\* back, and the kept last words (`abnormalExitHandlerWithRestore`).
ClaimCloseEnd ==
    /\ Design = "c" /\ phase = "exit" /\ hstage = "end"
    /\ tty' = IF RestoresTty THEN "cooked" ELSE tty
    /\ screen' = "normal"
    /\ phase' = "ended" /\ endCause' = "signal" /\ closeSig' = "HUP"
    /\ said' = IF taken THEN said ELSE Say(words)
    /\ TakeWords
    /\ UNCHANGED <<fixed, req, rec, stage, clock, exitOn, claim, enders, worker,
                   turn, kids, blocked, saved, sessOpen, cstage, inExit, holder,
                   words, hstage>>

\* The closer thread cuts the exit. two_enders plants a closer that cuts
\* exit_finishing too, and close_during_exit one that cuts an exit a close on
\* its own thread took, as when its claim was a signal's number.
CutAt(sig) ==
    /\ Design = "c" /\ phase = "exit" /\ closerUp /\ cstage = "none"
    /\ \/ claim = "running"
       \/ Bug = "two_enders" /\ claim = "finishing"
       \/ Bug = "close_during_exit" /\ claim = "close"
    /\ claim' = IF claim = "running" THEN "cut" ELSE claim
    /\ enders' = enders \cup {"closer"}
    /\ cstage' = "save"
    /\ closeSig' = sig
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, stage, endCause, clock,
                   exitOn, worker, turn, kids, blocked, saved, sessOpen,
                   lastVars>>

\* The watchdog, at CutTime (deadline - save_and_stop_reserve_ms).
Watchdog ==
    /\ Bug # "no_deadline" /\ clock >= CutTime
    /\ CutAt(closeSig)

\* A SIGTERM, SIGHUP, or SIGINT during the exit cuts it at once.
SignalCut(s) ==
    /\ ClosesOn(s)
    /\ CutAt(s)

\* The cut's saveAndStop, its waits ending by the deadline.
CutSave ==
    /\ Design = "c" /\ phase = "exit" /\ cstage = "save" /\ Bug # "cut_skips_save"
    /\ rec' = IF req = "running" THEN "clean" ELSE rec
    /\ turn' = IF turn = "open" /\ sessOpen THEN "marked" ELSE turn
    /\ kids' = IF kids = "running" THEN "stopped" ELSE kids
    /\ saved' = TRUE /\ cstage' = "end"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, closeSig, stage, endCause,
                   clock, exitOn, claim, enders, worker, blocked, sessOpen,
                   lastVars>>

\* The cut gives the tty back if main had not, says the last words main
\* kept, and ends fx: with status 0 for a deadline (closeSig "none"), by the
\* signal for a signal's cut (`app_lifecycle.exitCutFinish`).
CutEnd ==
    /\ Design = "c" /\ phase = "exit"
    /\ \/ cstage = "end"
       \/ cstage = "save" /\ Bug = "cut_skips_save"
    /\ tty' = IF RestoresTty THEN "cooked" ELSE tty
    /\ screen' = "normal"
    /\ phase' = "ended" /\ endCause' = "cut"
    /\ said' = IF taken THEN said ELSE Say(words)
    /\ TakeWords
    /\ UNCHANGED <<fixed, req, rec, closeSig, stage, clock, exitOn, claim,
                   enders, worker, turn, kids, blocked, saved, sessOpen, cstage,
                   inExit, holder, words, hstage>>

\* The turn's worker ends, or never does. Its request ends with it.
WorkerEnd ==
    /\ Timed /\ worker = "running"
    /\ \/ phase \in {"shut", "errshut"}
       \/ phase = "exit" /\ claim \in {"running", "free"}
    /\ worker' = "ended" /\ req' = "none"
    /\ UNCHANGED <<fixed, phase, tty, screen, rec, closeSig, stage, endCause,
                   clock, exitOn, claim, enders, turn, kids, blocked, saved,
                   sessOpen, cstage, lastVars>>

KidEnd ==
    /\ Timed /\ Alive /\ kids = "running"
    /\ kids' = "ended"
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, stage,
                   endCause, clock, exitOn, claim, enders, worker, turn, blocked,
                   saved, sessOpen, cstage, lastVars>>

\* Time passes. In design c, at any point of the exit until a timer is due.
\* In design a, while Persist joins the worker, the one wait it has.
Tick ==
    /\ Timed /\ Alive /\ exitOn /\ clock < MaxClock
    /\ IF Design = "c"
       THEN phase = "exit" /\ ~Due
       ELSE /\ phase \in {"shut", "errshut"} /\ stage = "persist"
            /\ worker = "running" /\ ~closing
    /\ clock' = clock + 1
    /\ UNCHANGED <<fixed, phase, tty, screen, req, rec, closeSig, stage,
                   endCause, exitOn, claim, enders, worker, turn, kids, blocked,
                   saved, sessOpen, cstage, lastVars>>

Done == phase = "ended" /\ UNCHANGED vars

-----------------------------------------------------------------------------

Next ==
    \/ EarlyInstall \/ RawOn \/ CurrentInstall
    \/ OpenAlt \/ CloseAlt \/ StartReq \/ FinishReq
    \/ Block \/ Unblock
    \/ GracefulInt \/ LoopExit
    \/ ExitUser \/ RunError \/ ReleaseAlt \/ UninstallBeforeRaw \/ DisableRaw \/ Persist \/ UninstallAfterPersist \/ Finish
    \/ CloseFinish
    \/ \E s \in Sigs : SigKill(s) \/ CloseNow(s) \/ CloseStart(s)
    \/ \E cause \in {"user", "error"} : KeyExit(cause)
    \/ MainRelease \/ MainWait \/ MainCutExit \/ MainCommit \/ MainClose
    \/ MainBlock \/ MainUnblock \/ MainAuth \/ MainHooks
    \/ MainKeep \/ MainBegin \/ MainSkipBegin
    \/ FinishStart \/ MainSave \/ Claimed \/ MainWords \/ MainEnd \/ LineFire \/ LineWrite
    \/ ClaimClose \/ ClaimCloseSave \/ ClaimCloseEnd
    \/ Watchdog \/ CutSave \/ CutEnd
    \/ \E s \in Sigs : SignalCut(s) \/ SignalAfterClaim(s) \/ LateSignalEnds(s)
    \/ WorkerEnd \/ KidEnd \/ Tick
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules. Each one is an invariant that the configs name.                  *)

TtyRestored == endCause \in {"signal", "cut"} => (tty = "cooked" /\ screen = "normal")

NormalTtyRestored ==
    (phase = "ended" /\ endCause \in {"user", "error", "graceful_sig"})
        => tty = "cooked"

CloseSavesRequest ==
    (endCause \in {"signal", "graceful_sig"} /\ sigWithReq) => rec = "clean"

\* Designs "current", "a", and "b" only: design c's exit takes a SIGINT as a
\* cut, and CutSaves says the cut still saves.
ShutdownNotCut == Design \in {"current", "a", "b"} => ~cut

CutSaves == (phase = "ended" /\ endCause = "cut") => saved

OneCloser == closeRuns <= 1 /\ Cardinality(enders) <= 1

ExitWithinBudget == (exitOn /\ Alive) => clock <= Deadline

\* The next launch resumes every turn: none is open and unmarked, none is
\* cancelled, and a request still in flight is saved clean
\* (tests/tla/recovery/HeadlessClose.tla CloseResumes, NoFalseCrash).
SessionResumable ==
    (phase = "ended" /\ exitOn)
        => /\ turn \in {"none", "committed", "marked"}
           /\ (req = "running" => rec = "clean")

\* tests/tla/recovery/HeadlessClose.tla ChildrenStopped and StopsByKind:
\* every child stopped by its kind, or its stop's wait ended.
ChildrenStopped == (phase = "ended" /\ (exitOn \/ inExit)) => kids # "running"

\* The exit's last words, in full, on every end once the exit began.
LastWords == (phase = "ended" /\ exitOn /\ inExit) => said = "full"

\* The stopping line is never written after the last words, and no end
\* leaves it on the screen. The line needs no width here: fx writes only a
\* form narrower than the terminal, or none (`ui_render.stoppingLineForm`),
\* with the cursor back on its first column, and the erase clears from there
\* to the end of the screen. That clears every row a pane narrowed later
\* rewraps it onto, and never a row above it.
LineClean == /\ line # "late"
             /\ (phase = "ended" => line # "shown")
=============================================================================
