--------------------------- MODULE MonitorRecords ---------------------------
(***************************************************************************)
(* How monitor saved records and log folders survive quit, session switch, *)
(* /fork, /close, and crash without losing recent changes or clobbering    *)
(* another fx process's live session (RULES D2, RULES D8). Models                  *)
(* src/core/monitor/{monitor,saved,output_log}.zig,                        *)
(* src/core/app/app_monitor_runtime.zig, and                               *)
(* src/core/app/app_session_runtime.zig (closeV2Session).                  *)
(*                                                                         *)
(* Key rules checked:                                                      *)
(*   - Every monitor record/log write and clear happens only while the     *)
(*     process holds the session's exclusive writer lock (never in         *)
(*     stopDeparted after v2.close()).                                     *)
(*   - Closing a session (Quit, Switch, Fork, CloseInstance) flushes any   *)
(*     unsaved start/stop immediately (bypassing the 1s saveDue window),   *)
(*     keeps the record and logs if any monitor runs, and removes stale    *)
(*     logs when none runs.                                                *)
(*   - Opening a session restarts the monitors its record holds; the       *)
(*     record stays on disk, so closing again at once keeps them.          *)
(*   - A fork opens a fresh session ID with no record while its source     *)
(*     session keeps its record.                                           *)
(*   - An unsaved conversation ("none") never writes a record.             *)
(* Which saved monitors restart and which stay paused is in                *)
(* MonitorRecovery.tla.                                                    *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Mode

Sessions == {"A", "B", "F"}
Monitors == {"m1", "m2"}

Modes == {
    "design",
    "mutant_quit_deletes",
    "mutant_skip_flush",
    "mutant_clear_on_load",
    "mutant_write_after_unlock"
}

ASSUME Mode \in Modes

VARIABLES
    openSession,      \* "none" (closed/unsaved) or a session in Sessions held by p1
    p2Lock,           \* "none" or a session in Sessions held by another fx process
    live,             \* SUBSET Monitors currently running in p1
    unsaved,          \* BOOLEAN: p1 changed live within 1s saveDue window
    record,           \* [Sessions -> SUBSET Monitors] on disk
    logs,             \* [Sessions -> BOOLEAN] session log folder on disk
    expected,         \* [Sessions -> SUBSET Monitors] oracle for cleanly closed sessions
    hasExpected,      \* [Sessions -> BOOLEAN] TRUE once cleanly closed (not crashed)
    clobbered         \* BOOLEAN: p1 touched disk for a session whose lock p2 holds

vars == <<openSession, p2Lock, live, unsaved, record, logs, expected,
          hasExpected, clobbered>>

Init ==
    /\ openSession = "none"
    /\ p2Lock = "none"
    /\ live = {}
    /\ unsaved = FALSE
    /\ record = [s \in Sessions |-> {}]
    /\ logs = [s \in Sessions |-> FALSE]
    /\ expected = [s \in Sessions |-> {}]
    /\ hasExpected = [s \in Sessions |-> FALSE]
    /\ clobbered = FALSE

\* Helper: flush `live` into `record[s]` under `s`'s lock on a clean close.
\* Mirrors `Registry.takeChangeLocked`.
FlushRecord(s) ==
    IF Mode = "mutant_quit_deletes" THEN {}
    ELSE IF Mode = "mutant_skip_flush" THEN record[s]
    ELSE IF unsaved THEN live
    ELSE record[s]

FlushLogs(s) ==
    IF Mode = "mutant_quit_deletes" THEN FALSE
    ELSE IF live # {} THEN logs[s]
    ELSE FALSE

\* Start a monitor in the currently open session (or unsaved conversation).
StartMonitor ==
    /\ \E m \in Monitors :
        /\ m \notin live
        /\ live' = live \cup {m}
        /\ unsaved' = (openSession # "none")
        /\ logs' = IF openSession # "none" THEN [logs EXCEPT ![openSession] = TRUE] ELSE logs
        /\ UNCHANGED <<openSession, p2Lock, record, expected, hasExpected, clobbered>>

\* Intentional end (`monitor stop`, command exit, `until`, 100-event cap).
EndMonitorIntentional ==
    /\ \E m \in live :
        /\ live' = live \ {m}
        /\ unsaved' = (openSession # "none")
        /\ UNCHANGED <<openSession, p2Lock, record, logs, expected, hasExpected,
                       clobbered>>

\* Periodic rate-limited save (`saveChange` when `saveDue`).
PeriodicSave ==
    /\ unsaved
    /\ openSession # "none"
    /\ record' = [record EXCEPT ![openSession] = live]
    /\ unsaved' = FALSE
    /\ UNCHANGED <<openSession, p2Lock, live, logs, expected, hasExpected,
                   clobbered>>

\* User-chosen Quit or /close of the first instance.
QuitOrClose ==
    /\ openSession # "none"
    /\ LET s == openSession IN
       /\ record' = [record EXCEPT ![s] = FlushRecord(s)]
       /\ logs' = [logs EXCEPT ![s] = FlushLogs(s)]
       /\ expected' = [expected EXCEPT ![s] = live]
       /\ hasExpected' = [hasExpected EXCEPT ![s] = TRUE]
       /\ openSession' = "none"
       /\ live' = {}
       /\ unsaved' = FALSE
       /\ UNCHANGED <<p2Lock, clobbered>>

\* Open or resume a saved session (e.g. `fx -r`, `/resume`, picker) when
\* unlocked. Its saved monitors restart; the record stays on disk.
OpenOrSwitchSession ==
    /\ \E target \in {"A", "B"} :
        /\ target # openSession
        /\ target # p2Lock
        /\ LET old == openSession
               recAfterOld == IF old # "none" THEN [record EXCEPT ![old] = FlushRecord(old)] ELSE record
               logAfterOld == IF old # "none" THEN [logs EXCEPT ![old] = FlushLogs(old)] ELSE logs
           IN
           /\ openSession' = target
           /\ live' = record[target]
           /\ unsaved' = FALSE
           /\ record' = IF Mode = "mutant_clear_on_load"
                        THEN [recAfterOld EXCEPT ![target] = {}]
                        ELSE recAfterOld
           /\ logs' = logAfterOld
           /\ expected' = IF old # "none" THEN [expected EXCEPT ![old] = live] ELSE expected
           /\ hasExpected' = IF old # "none" THEN [hasExpected EXCEPT ![old] = TRUE] ELSE hasExpected
           /\ UNCHANGED <<p2Lock, clobbered>>

\* Fork from an open saved session into fresh session "F".
ForkSession ==
    /\ openSession \in {"A", "B"}
    /\ "F" # p2Lock
    /\ record["F"] = {}
    /\ LET src == openSession IN
       /\ openSession' = "F"
       /\ live' = {}
       /\ unsaved' = FALSE
       /\ record' = [record EXCEPT ![src] = FlushRecord(src), !["F"] = {}]
       /\ logs' = [logs EXCEPT ![src] = FlushLogs(src), !["F"] = FALSE]
       /\ expected' = [expected EXCEPT ![src] = live]
       /\ hasExpected' = [hasExpected EXCEPT ![src] = TRUE]
       /\ UNCHANGED <<p2Lock, clobbered>>

\* Crash (`kill -9`): no flush, record stays as last saved, lock released.
Crash ==
    /\ openSession # "none"
    /\ openSession' = "none"
    /\ live' = {}
    /\ unsaved' = FALSE
    /\ hasExpected' = [hasExpected EXCEPT ![openSession] = FALSE]
    /\ UNCHANGED <<p2Lock, record, logs, expected, clobbered>>

\* Second fx process acquires a session lock when p1 does not hold it.
P2Acquire ==
    /\ p2Lock = "none"
    /\ \E s \in {"A", "B"} :
        /\ s # openSession
        /\ p2Lock' = s
        /\ UNCHANGED <<openSession, live, unsaved, record, logs, expected,
                       hasExpected, clobbered>>

P2Release ==
    /\ p2Lock # "none"
    /\ p2Lock' = "none"
    /\ UNCHANGED <<openSession, live, unsaved, record, logs, expected,
                   hasExpected, clobbered>>

\* Mutant-only action: clearing/writing a departed session's files after unlock
\* (what stopDeparted used to do after v2.close() released the lock).
PostUnlockWriteBug ==
    /\ Mode = "mutant_write_after_unlock"
    /\ p2Lock # "none"
    /\ clobbered' = TRUE
    /\ UNCHANGED <<openSession, p2Lock, live, unsaved, record, logs, expected,
                   hasExpected>>

Next ==
    \/ StartMonitor
    \/ EndMonitorIntentional
    \/ PeriodicSave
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

\* Exclusive session writer lock (RULES D2).
ExclusiveLock == openSession # "none" => p2Lock # openSession

\* Clean quit/switch/fork/close preserves all live monitors (even unsaved < 1s),
\* including monitors that restarted on open, and never keeps intentionally
\* stopped monitors.
QuitKeepsRecord ==
    \A s \in Sessions :
        (s # openSession /\ hasExpected[s]) => record[s] = expected[s]

\* No concurrent process clobbering (RULES D2).
NoConcurrentClobber == ~clobbered

\* Disk stays bounded: a cleanly closed session with empty record has no logs.
LogsBounded ==
    \A s \in Sessions :
        (s # openSession /\ hasExpected[s] /\ expected[s] = {}) => ~logs[s]
=============================================================================
