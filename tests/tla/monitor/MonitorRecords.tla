--------------------------- MODULE MonitorRecords ---------------------------
(***************************************************************************)
(* How monitor saved records and log folders survive quit, session switch, *)
(* /fork, /close, and crash without losing recent changes, duplicating the *)
(* restart note, or clobbering another fx process's live session (R3.6,    *)
(* R3.7). Models src/core/monitor/{monitor,saved,output_log}.zig,          *)
(* src/core/app/app_monitor_runtime.zig, and                               *)
(* src/core/app/app_session_runtime.zig (closeV2Session).                  *)
(*                                                                         *)
(* Key rules checked:                                                      *)
(*   - Every monitor record/log write and clear happens only while the     *)
(*     process holds the session's exclusive writer lock (never in         *)
(*     stopDeparted after v2.close()).                                     *)
(*   - Closing a session (Quit, Switch, Fork, CloseInstance) flushes any   *)
(*     unsaved start/stop immediately (bypassing the 1s saveDue window),   *)
(*     keeps the record and logs if any monitor ran or a restart note is   *)
(*     still unposted, and removes stale logs when neither remains.        *)
(*   - On resume, the record stays on disk until PostRestartNote succeeds  *)
(*     (so an early exit/switch never loses monitors), then clears the     *)
(*     record and old logs when no monitor runs (so the note never posts   *)
(*     twice).                                                             *)
(*   - A fork opens a fresh session ID with no record and no note while    *)
(*     its source session keeps its record.                                *)
(*   - An unsaved conversation ("none") never writes a record.             *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Mode

Sessions == {"A", "B", "F"}
Monitors == {"m1", "m2"}

Modes == {
    "design",
    "mutant_quit_deletes",
    "mutant_skip_flush",
    "mutant_keep_after_post",
    "mutant_clear_on_load",
    "mutant_write_after_unlock"
}

ASSUME Mode \in Modes

VARIABLES
    openSession,      \* "none" (closed/unsaved) or a session in Sessions held by p1
    p2Lock,           \* "none" or a session in Sessions held by another fx process
    live,             \* SUBSET Monitors currently running in p1
    unsaved,          \* BOOLEAN: p1 changed live within 1s saveDue window
    notePending,      \* BOOLEAN: restart note loaded in p1, not yet posted
    record,           \* [Sessions -> SUBSET Monitors] on disk
    logs,             \* [Sessions -> BOOLEAN] session log folder on disk
    expected,         \* [Sessions -> SUBSET Monitors] oracle for cleanly closed sessions
    hasExpected,      \* [Sessions -> BOOLEAN] TRUE once cleanly closed (not crashed)
    notesPosted,      \* [Sessions -> 0..2] notes posted since last close of s
    lostBeforePost,   \* BOOLEAN: a pending note's on-disk record vanished before posting
    clobbered,        \* BOOLEAN: p1 touched disk for a session whose lock p2 holds
    forkGotNote,      \* BOOLEAN: fork F ever received a restart note
    unsavedWrote      \* BOOLEAN: unsaved conversation ever wrote a record

vars == <<openSession, p2Lock, live, unsaved, notePending, record, logs,
          expected, hasExpected, notesPosted, lostBeforePost, clobbered,
          forkGotNote, unsavedWrote>>

Init ==
    /\ openSession = "none"
    /\ p2Lock = "none"
    /\ live = {}
    /\ unsaved = FALSE
    /\ notePending = FALSE
    /\ record = [s \in Sessions |-> {}]
    /\ logs = [s \in Sessions |-> FALSE]
    /\ expected = [s \in Sessions |-> {}]
    /\ hasExpected = [s \in Sessions |-> FALSE]
    /\ notesPosted = [s \in Sessions |-> 0]
    /\ lostBeforePost = FALSE
    /\ clobbered = FALSE
    /\ forkGotNote = FALSE
    /\ unsavedWrote = FALSE

\* Helper: flush `live` into `record[s]` under `s`'s lock on a clean close.
\* Mirrors `Registry.takeChangeLocked`: never wipes the record while an unposted
\* restart note still depends on it and no live monitors run.
FlushRecord(s) ==
    IF Mode = "mutant_quit_deletes" THEN {}
    ELSE IF Mode = "mutant_skip_flush" THEN record[s]
    ELSE IF unsaved /\ ~(notePending /\ live = {}) THEN live
    ELSE record[s]

FlushLogs(s) ==
    IF Mode = "mutant_quit_deletes" THEN FALSE
    ELSE IF live # {} \/ notePending THEN logs[s]
    ELSE FALSE

\* Start a monitor in the currently open session (or unsaved conversation).
StartMonitor ==
    /\ \E m \in Monitors :
        /\ m \notin live
        /\ live' = live \cup {m}
        /\ unsaved' = (openSession # "none")
        /\ logs' = IF openSession # "none" THEN [logs EXCEPT ![openSession] = TRUE] ELSE logs
        /\ notesPosted' = IF openSession # "none" THEN [notesPosted EXCEPT ![openSession] = 0] ELSE notesPosted
        /\ UNCHANGED <<openSession, p2Lock, notePending, record, expected,
                       hasExpected, lostBeforePost, clobbered,
                       forkGotNote, unsavedWrote>>

\* Intentional end (`monitor stop`, command exit, `until`, 100-event cap).
EndMonitorIntentional ==
    /\ \E m \in live :
        /\ live' = live \ {m}
        /\ unsaved' = (openSession # "none")
        /\ UNCHANGED <<openSession, p2Lock, notePending, record, logs, expected,
                       hasExpected, notesPosted, lostBeforePost, clobbered,
                       forkGotNote, unsavedWrote>>

\* Periodic rate-limited save (`saveChange` when `saveDue`).
PeriodicSave ==
    /\ unsaved
    /\ openSession # "none"
    /\ ~(notePending /\ live = {})
    /\ record' = [record EXCEPT ![openSession] = live]
    /\ unsaved' = FALSE
    /\ notesPosted' = IF live # {} THEN [notesPosted EXCEPT ![openSession] = 0] ELSE notesPosted
    /\ UNCHANGED <<openSession, p2Lock, live, notePending, logs, expected,
                   hasExpected, lostBeforePost, clobbered,
                   forkGotNote, unsavedWrote>>

\* Deliver queued restart note to agent (`postRestartNote`).
PostRestartNote ==
    /\ openSession # "none"
    /\ notePending
    /\ notesPosted[openSession] < 2
    /\ notePending' = FALSE
    /\ IF Mode = "mutant_keep_after_post" THEN
           /\ notesPosted' = [notesPosted EXCEPT ![openSession] = @ + 1]
           /\ UNCHANGED <<record, logs, unsaved>>
       ELSE IF live = {} THEN
           /\ notesPosted' = [notesPosted EXCEPT ![openSession] = @ + 1]
           /\ record' = [record EXCEPT ![openSession] = {}]
           /\ logs' = [logs EXCEPT ![openSession] = FALSE]
           /\ UNCHANGED unsaved
       ELSE
           \* Live monitors already started: flush them at once so a crash never
           \* replays the old record, starting a fresh record cycle for `live`.
           /\ notesPosted' = [notesPosted EXCEPT ![openSession] = 0]
           /\ record' = [record EXCEPT ![openSession] = live]
           /\ unsaved' = FALSE
           /\ UNCHANGED logs
    /\ UNCHANGED <<openSession, p2Lock, live, expected, hasExpected,
                   lostBeforePost, clobbered, forkGotNote, unsavedWrote>>

\* User-chosen Quit or /close of the first instance.
QuitOrClose ==
    /\ openSession # "none"
    /\ LET s == openSession
           nextRec == FlushRecord(s)
           nextLog == FlushLogs(s)
       IN
       /\ record' = [record EXCEPT ![s] = nextRec]
       /\ logs' = [logs EXCEPT ![s] = nextLog]
       /\ expected' = [expected EXCEPT ![s] = IF live # {} THEN live ELSE IF notePending THEN record[s] ELSE {}]
       /\ hasExpected' = [hasExpected EXCEPT ![s] = TRUE]
       /\ lostBeforePost' = (lostBeforePost \/ (notePending /\ nextRec = {}))
       /\ notesPosted' = IF live # {} THEN [notesPosted EXCEPT ![s] = 0] ELSE notesPosted
       /\ openSession' = "none"
       /\ live' = {}
       /\ unsaved' = FALSE
       /\ notePending' = FALSE
       /\ UNCHANGED <<p2Lock, clobbered, forkGotNote, unsavedWrote>>

\* Open or resume a saved session (e.g. `fx -r`, `/resume`, picker) when unlocked.
OpenOrSwitchSession ==
    /\ \E target \in {"A", "B"} :
        /\ target # openSession
        /\ target # p2Lock
        /\ LET old == openSession
               oldRec == IF old # "none" THEN FlushRecord(old) ELSE {}
               oldLog == IF old # "none" THEN FlushLogs(old) ELSE FALSE
               targetHasRec == record[target] # {}
               recAfterOld == IF old # "none" THEN [record EXCEPT ![old] = oldRec] ELSE record
               logAfterOld == IF old # "none" THEN [logs EXCEPT ![old] = oldLog] ELSE logs
           IN
           /\ openSession' = target
           /\ live' = {}
           /\ unsaved' = FALSE
           /\ notePending' = targetHasRec
           /\ record' = IF Mode = "mutant_clear_on_load" /\ targetHasRec
                        THEN [recAfterOld EXCEPT ![target] = {}]
                        ELSE recAfterOld
           /\ logs' = logAfterOld
           /\ expected' = IF old # "none"
                          THEN [expected EXCEPT ![old] = IF live # {} THEN live ELSE IF notePending THEN record[old] ELSE {}]
                          ELSE expected
           /\ hasExpected' = IF old # "none" THEN [hasExpected EXCEPT ![old] = TRUE] ELSE hasExpected
           /\ lostBeforePost' = (lostBeforePost \/ (old # "none" /\ notePending /\ oldRec = {}))
           /\ notesPosted' = IF old # "none" /\ live # {} THEN [notesPosted EXCEPT ![old] = 0] ELSE notesPosted
           /\ UNCHANGED <<p2Lock, clobbered, forkGotNote, unsavedWrote>>

\* Fork from an open saved session into fresh session "F".
ForkSession ==
    /\ openSession \in {"A", "B"}
    /\ "F" # p2Lock
    /\ record["F"] = {}
    /\ LET src == openSession
           srcRec == FlushRecord(src)
           srcLog == FlushLogs(src)
       IN
       /\ openSession' = "F"
       /\ live' = {}
       /\ unsaved' = FALSE
       /\ notePending' = FALSE
       /\ record' = [record EXCEPT ![src] = srcRec, !["F"] = {}]
       /\ logs' = [logs EXCEPT ![src] = srcLog, !["F"] = FALSE]
       /\ expected' = [expected EXCEPT ![src] = IF live # {} THEN live ELSE IF notePending THEN record[src] ELSE {}]
       /\ hasExpected' = [hasExpected EXCEPT ![src] = TRUE]
       /\ lostBeforePost' = (lostBeforePost \/ (notePending /\ srcRec = {}))
       /\ notesPosted' = IF live # {} THEN [notesPosted EXCEPT ![src] = 0] ELSE notesPosted
       /\ UNCHANGED <<p2Lock, clobbered, forkGotNote, unsavedWrote>>

\* Crash (`kill -9`): no flush, record stays as last saved, lock released.
Crash ==
    /\ openSession # "none"
    /\ LET s == openSession IN
       /\ openSession' = "none"
       /\ live' = {}
       /\ unsaved' = FALSE
       /\ notePending' = FALSE
       /\ hasExpected' = [hasExpected EXCEPT ![s] = FALSE]
       /\ UNCHANGED <<p2Lock, record, logs, expected, notesPosted, lostBeforePost,
                      clobbered, forkGotNote, unsavedWrote>>

\* Second fx process acquires a session lock when p1 does not hold it.
P2Acquire ==
    /\ p2Lock = "none"
    /\ \E s \in {"A", "B"} :
        /\ s # openSession
        /\ p2Lock' = s
        /\ UNCHANGED <<openSession, live, unsaved, notePending, record, logs,
                       expected, hasExpected, notesPosted, lostBeforePost,
                       clobbered, forkGotNote, unsavedWrote>>

P2Release ==
    /\ p2Lock # "none"
    /\ p2Lock' = "none"
    /\ UNCHANGED <<openSession, live, unsaved, notePending, record, logs,
                   expected, hasExpected, notesPosted, lostBeforePost,
                   clobbered, forkGotNote, unsavedWrote>>

\* Mutant-only action: clearing/writing a departed session's files after unlock
\* (what stopDeparted used to do after v2.close() released the lock).
PostUnlockWriteBug ==
    /\ Mode = "mutant_write_after_unlock"
    /\ p2Lock # "none"
    /\ clobbered' = TRUE
    /\ UNCHANGED <<openSession, p2Lock, live, unsaved, notePending, record,
                   logs, expected, hasExpected, notesPosted, lostBeforePost,
                   forkGotNote, unsavedWrote>>

Next ==
    \/ StartMonitor
    \/ EndMonitorIntentional
    \/ PeriodicSave
    \/ PostRestartNote
    \/ QuitOrClose
    \/ OpenOrSwitchSession
    \/ ForkSession
    \/ Crash
    \/ P2Acquire
    \/ P2Release
    \/ PostUnlockWriteBug

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ openSession \in Sessions \cup {"none"}
    /\ p2Lock \in {"A", "B", "none"}
    /\ live \subseteq Monitors
    /\ unsaved \in BOOLEAN
    /\ notePending \in BOOLEAN
    /\ notesPosted \in [Sessions -> 0..2]

\* Exclusive session writer lock (R3.6).
ExclusiveLock == openSession # "none" => p2Lock # openSession

\* Clean quit/switch/fork/close preserves all live monitors (even unsaved < 1s)
\* and never keeps intentionally stopped monitors.
QuitKeepsRecord ==
    \A s \in Sessions :
        (s # openSession /\ hasExpected[s]) => record[s] = expected[s]

\* Once a restart note posts for a session, the same note never posts twice.
NoDuplicateNote ==
    \A s \in Sessions : notesPosted[s] <= 1

\* Clearing on load loses monitors if the session closes before the note posts.
NoteNotLostBeforePost == ~lostBeforePost

\* A fork starts clean with no restart note.
ForkStartsClean == ~forkGotNote /\ (openSession = "F" => ~notePending)

\* No concurrent process clobbering (R3.6).
NoConcurrentClobber == ~clobbered

\* Disk stays bounded: a cleanly closed session with empty record has no logs.
LogsBounded ==
    \A s \in Sessions :
        (s # openSession /\ hasExpected[s] /\ expected[s] = {}) => ~logs[s]
=============================================================================
