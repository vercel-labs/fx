------------------------------ MODULE Monitor ------------------------------
(***************************************************************************)
(* How a monitor's output reaches the agent (src/core/monitor/,            *)
(* src/core/app/app_monitor_runtime.zig).                                  *)
(*                                                                         *)
(* A monitor is a shell command registered under a stable mon-N ID. On the *)
(* existing managed_execution worker, raw output writes directly to        *)
(* mon-N.log (applying pipe backpressure on slow storage, surfacing a      *)
(* write failure once) and scans whole real lines for `until` ahead of the *)
(* 1 MiB bounded preview, latching the first matching line across preview  *)
(* clipping and poll retries. Once a second the main loop reads the        *)
(* bounded preview + latched match under a delivery reservation and passes *)
(* it to Registry.ingest:                                                  *)
(*   1. `until` on whole real lines (reassembling lines split across reads *)
(*      and flushing a trailing partial line at EOF, while ignoring a      *)
(*      display-only synthetic gap marker and cut fragments on clipped     *)
(*      output): the first matching real line ends the monitor at once,    *)
(*      bypassing Gap, repeat dedupe, and the MaxEvents tie.               *)
(*   2. A partial line stays in the preview until newline or EOF. Only    *)
(*      complete lines enter the ordinary event buffer during Gap.         *)
(*   3. Running and due: blank and repeat output are committed with no     *)
(*      event (repeat restarts Gap).                                       *)
(*   4. Command exit or reaching MaxEvents (100 in code) ends the monitor  *)
(*      and removes it from the registry.                                  *)
(*                                                                         *)
(* There is no per-monitor hold or digest: each ordinary event posts       *)
(* directly to the worker's queue as `.message` (respecting QueueCap, 64   *)
(* in code, so monitors never block subagent messages; an ordinary event   *)
(* when full is logged to mon-N.log and dropped without counting toward    *)
(* MaxEvents). Every terminal event (`until`, MaxEvents, command exit)     *)
(* posts as `.report`, which is never refused on QueueFull and never       *)
(* consumes a `.message` slot.                                             *)
(*                                                                         *)
(* AgentStop removes the monitor silently (cancelling any in-flight read). *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxLines,   \* lines/fragments the command may print
    Gap,        \* least ticks between ordinary events
    MaxTicks,   \* clock bound
    QueueCap,   \* worker `.message` queue cap (64 in code)
    MaxEvents,  \* event cap per monitor (100 in code)
    Mode

Modes == {
    "design",
    "current_no_until",
    "current_no_cap",
    "current_bounded_delta",
    "mutant_ignore_gap",
    "mutant_wake_quiet",
    "mutant_wake_fragment",
    "mutant_no_dedupe",
    "mutant_until_waits_gap",
    "mutant_until_deduped",
    "mutant_until_gap_false",
    "mutant_until_skip_clipped",
    "mutant_cancel_drops_match",
    "mutant_overwrite_match",
    "mutant_poll_double_log",
    "mutant_async_log_queue",
    "mutant_log_err_silent",
    "mutant_log_err_spam",
    "mutant_cap_missed",
    "mutant_tie_wrong",
    "mutant_stop_sends_end",
    "mutant_event_after_end",
    "mutant_post_when_full",
    "mutant_drop_final_on_full"
}

ASSUME /\ MaxLines \in 1..5 /\ Gap \in 1..4 /\ MaxTicks \in 1..8
       /\ QueueCap \in 1..2 /\ MaxEvents \in 1..4 /\ Mode \in Modes

VARIABLES
    cmd,              \* "running", "exited", "stopped"
    now,              \* clock tick
    printed,          \* lines/fragments printed by command
    pendingLines,     \* complete lines waiting in managed_execution
    pendingVal,       \* 0 none, 1, 2, or 3 mixed
    pendingHasUntil,  \* whether a complete pending line matches `until`
    pendingPartial,   \* 0 none, 1 first half of a split line in pending
    bufPartial,       \* 0 none, 1 first half buffered in monitor partial_line
    reading,          \* delivery reservation active
    resLines,         \* complete lines in reservation
    resVal,           \* text tag of reservation
    resHasUntil,      \* reservation completes an `until` line
    resPartial,       \* reservation ends with incomplete line
    resEnded,         \* reservation observed cmd # "running"
    msgQueue,         \* `.message` items in worker queue (shared with subagents)
    reportQueue,      \* `.report` items in worker queue (terminal monitor events)
    events,           \* events emitted and posted by this monitor
    hasLast,          \* whether a prior event/repeat set lastAt
    lastAt,           \* tick of last event/repeat
    lastText,         \* text tag of last event
    ended,            \* monitor reached a terminal condition and left registry
    endReason,        \* "none", "until", "limit", "command", "stop"
    cmdStopNeeded,    \* async stop requested for backing exec_id
    untilSawRead,     \* Ingest processed an `until` line (not stopped)
    untilDelayed,     \* an `until` line was forced to wait on Gap
    tieSaw,           \* `until` matched on the exact MaxEvents-th event
    finalDropped,     \* a terminal event was dropped due to QueueFull
    latchedMatch,     \* 0 none, 1..2 first whole `until` tag captured ahead of preview
    logWrites,        \* direct log writes committed (<= printed)
    storageSlow,      \* backing log storage is currently slow/stalled
    logQueue,         \* async log queue depth (always 0 under pipe backpressure)
    logErr            \* "none", "unseen", "shown", "spammed"

logVars == <<latchedMatch, logWrites, storageSlow, logQueue, logErr>>

vars == <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
          pendingPartial, bufPartial, reading, resLines, resVal, resHasUntil,
          resPartial, resEnded, msgQueue, reportQueue, events, hasLast,
          lastAt, lastText, ended, endReason, cmdStopNeeded, untilSawRead,
          untilDelayed, tieSaw, finalDropped, latchedMatch, logWrites,
          storageSlow, logQueue, logErr>>

Init ==
    /\ cmd = "running" /\ now = 0 /\ printed = 0
    /\ pendingLines = 0 /\ pendingVal = 0 /\ pendingHasUntil = FALSE
    /\ pendingPartial = 0 /\ bufPartial = 0
    /\ reading = FALSE /\ resLines = 0 /\ resVal = 0 /\ resHasUntil = FALSE
    /\ resPartial = 0 /\ resEnded = FALSE
    /\ msgQueue = 0 /\ reportQueue = 0 /\ events = 0
    /\ hasLast = FALSE /\ lastAt = 0 /\ lastText = 0
    /\ ended = FALSE /\ endReason = "none" /\ cmdStopNeeded = FALSE
    /\ untilSawRead = FALSE /\ untilDelayed = FALSE /\ tieSaw = FALSE
    /\ finalDropped = FALSE
    /\ latchedMatch = 0 /\ logWrites = 0 /\ storageSlow = FALSE
    /\ logQueue = 0 /\ logErr = "none"

DirectLog(fail) ==
    IF ended \/ Mode = "mutant_poll_double_log" THEN
        UNCHANGED <<logWrites, logQueue, logErr>>
    ELSE IF storageSlow /\ Mode = "mutant_async_log_queue" THEN
        /\ logQueue' = IF logQueue < 2 THEN logQueue + 1 ELSE 2
        /\ UNCHANGED <<logWrites, logErr>>
    ELSE IF fail THEN
        /\ UNCHANGED <<logWrites, logQueue>>
        /\ logErr' = IF logErr = "none" THEN "unseen"
                     ELSE IF logErr = "shown" /\ Mode = "mutant_log_err_spam" THEN "spammed"
                     ELSE logErr
    ELSE
        /\ logWrites' = IF logWrites < MaxLines + 2 THEN logWrites + 1 ELSE logWrites
        /\ UNCHANGED <<logQueue, logErr>>

LatchUntil(tag) ==
    latchedMatch' = IF latchedMatch = 0 \/ Mode = "mutant_overwrite_match"
                       THEN tag ELSE latchedMatch

SurfaceLogErr ==
    logErr' = IF logErr = "unseen" /\ Mode # "mutant_log_err_silent"
                 THEN "shown" ELSE logErr

PrintNormal ==
    /\ cmd = "running" /\ printed < MaxLines /\ pendingPartial = 0
    /\ (~storageSlow \/ Mode = "mutant_async_log_queue")
    /\ \E v \in 1..2, logFail \in BOOLEAN :
        /\ pendingVal' = IF pendingLines = 0 THEN v ELSE IF pendingVal = v THEN v ELSE 3
        /\ DirectLog(logFail)
    /\ printed' = printed + 1 /\ pendingLines' = pendingLines + 1
    /\ UNCHANGED <<cmd, now, pendingHasUntil, pendingPartial, bufPartial, reading,
                   resLines, resVal, resHasUntil, resPartial, resEnded, msgQueue,
                   reportQueue, events, hasLast, lastAt, lastText, ended,
                   endReason, cmdStopNeeded, untilSawRead, untilDelayed, tieSaw,
                   finalDropped, latchedMatch, storageSlow>>

PrintUntil ==
    /\ cmd = "running" /\ printed < MaxLines /\ pendingPartial = 0
    /\ (~storageSlow \/ Mode = "mutant_async_log_queue")
    /\ \E v \in 1..2, logFail \in BOOLEAN :
        /\ pendingVal' = IF pendingLines = 0 THEN v ELSE IF pendingVal = v THEN v ELSE 3
        /\ LatchUntil(v)
        /\ DirectLog(logFail)
    /\ printed' = printed + 1 /\ pendingLines' = pendingLines + 1
    /\ pendingHasUntil' = TRUE
    /\ UNCHANGED <<cmd, now, pendingPartial, bufPartial, reading, resLines,
                   resVal, resHasUntil, resPartial, resEnded, msgQueue,
                   reportQueue, events, hasLast, lastAt, lastText, ended,
                   endReason, cmdStopNeeded, untilSawRead, untilDelayed, tieSaw,
                   finalDropped, storageSlow>>

PrintSplitFirst ==
    /\ cmd = "running" /\ printed < MaxLines /\ pendingPartial = 0 /\ bufPartial = 0
    /\ (~storageSlow \/ Mode = "mutant_async_log_queue")
    /\ \E logFail \in BOOLEAN : DirectLog(logFail)
    /\ printed' = printed + 1 /\ pendingPartial' = 1
    /\ UNCHANGED <<cmd, now, pendingLines, pendingVal, pendingHasUntil, bufPartial,
                   reading, resLines, resVal, resHasUntil, resPartial, resEnded,
                   msgQueue, reportQueue, events, hasLast, lastAt, lastText,
                   ended, endReason, cmdStopNeeded, untilSawRead, untilDelayed,
                   tieSaw, finalDropped, latchedMatch, storageSlow>>

PrintSplitSecond ==
    /\ cmd = "running" /\ (pendingPartial = 1 \/ bufPartial = 1) /\ printed < MaxLines
    /\ (~storageSlow \/ Mode = "mutant_async_log_queue")
    /\ \E isUntil \in BOOLEAN, logFail \in BOOLEAN :
        /\ pendingHasUntil' = (pendingHasUntil \/ isUntil)
        /\ IF isUntil THEN LatchUntil(1) ELSE UNCHANGED latchedMatch
        /\ DirectLog(logFail)
        /\ pendingVal' = IF pendingLines = 0 THEN 1 ELSE 3
        /\ pendingLines' = pendingLines + 1
        /\ pendingPartial' = 0
        /\ printed' = printed + 1
    /\ UNCHANGED <<cmd, now, bufPartial, reading, resLines, resVal, resHasUntil,
                   resPartial, resEnded, msgQueue, reportQueue, events, hasLast,
                   lastAt, lastText, ended, endReason, cmdStopNeeded,
                   untilSawRead, untilDelayed, tieSaw, finalDropped, storageSlow>>

\* 1 MiB preview overflows and drops unread preview lines; direct worker capture
\* keeps the latched first `until` match (unlike present bounded-delta polling).
ClipPreview ==
    /\ cmd = "running" /\ ~ended /\ (pendingLines > 0 \/ pendingPartial = 1)
    /\ pendingLines' = 0 /\ pendingVal' = 0
    /\ pendingHasUntil' = FALSE /\ pendingPartial' = 0
    /\ latchedMatch' = IF Mode = "current_bounded_delta" THEN 0 ELSE latchedMatch
    /\ UNCHANGED <<cmd, now, printed, bufPartial, reading, resLines, resVal,
                   resHasUntil, resPartial, resEnded, msgQueue, reportQueue,
                   events, hasLast, lastAt, lastText, ended, endReason,
                   cmdStopNeeded, untilSawRead, untilDelayed, tieSaw,
                   finalDropped, logWrites, storageSlow, logQueue, logErr>>

ToggleSlowStorage ==
    /\ cmd = "running" /\ ~ended /\ printed < MaxLines
    /\ storageSlow' = ~storageSlow
    /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                   pendingPartial, bufPartial, reading, resLines, resVal,
                   resHasUntil, resPartial, resEnded, msgQueue, reportQueue,
                   events, hasLast, lastAt, lastText, ended, endReason,
                   cmdStopNeeded, untilSawRead, untilDelayed, tieSaw,
                   finalDropped, latchedMatch, logWrites, logQueue, logErr>>

Exit ==
    /\ cmd = "running" /\ cmd' = "exited"
    /\ UNCHANGED <<now, printed, pendingLines, pendingVal, pendingHasUntil,
                   pendingPartial, bufPartial, reading, resLines, resVal,
                   resHasUntil, resPartial, resEnded, msgQueue, reportQueue,
                   events, hasLast, lastAt, lastText, ended, endReason,
                   cmdStopNeeded, untilSawRead, untilDelayed, tieSaw,
                   finalDropped, logVars>>

BgStop ==
    /\ cmdStopNeeded /\ cmd = "running"
    /\ cmd' = "stopped" /\ cmdStopNeeded' = FALSE
    /\ UNCHANGED <<now, printed, pendingLines, pendingVal, pendingHasUntil,
                   pendingPartial, bufPartial, reading, resLines, resVal,
                   resHasUntil, resPartial, resEnded, msgQueue, reportQueue,
                   events, hasLast, lastAt, lastText, ended, endReason,
                   untilSawRead, untilDelayed, tieSaw, finalDropped, logVars>>

Tick ==
    /\ now < MaxTicks /\ now' = now + 1
    /\ UNCHANGED <<cmd, printed, pendingLines, pendingVal, pendingHasUntil,
                   pendingPartial, bufPartial, reading, resLines, resVal,
                   resHasUntil, resPartial, resEnded, msgQueue, reportQueue,
                   events, hasLast, lastAt, lastText, ended, endReason,
                   cmdStopNeeded, untilSawRead, untilDelayed, tieSaw,
                   finalDropped, logVars>>

\* Another agent (subagent) posts a `.message`, which can fill the shared queue.
SubagentMsg ==
    /\ msgQueue < QueueCap /\ msgQueue' = msgQueue + 1
    /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                   pendingPartial, bufPartial, reading, resLines, resVal,
                   resHasUntil, resPartial, resEnded, reportQueue, events,
                   hasLast, lastAt, lastText, ended, endReason, cmdStopNeeded,
                   untilSawRead, untilDelayed, tieSaw, finalDropped, logVars>>

\* Agent takes all waiting messages/reports at its next step.
TakeMail ==
    /\ (msgQueue > 0 \/ reportQueue > 0)
    /\ msgQueue' = 0 /\ reportQueue' = 0
    /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                   pendingPartial, bufPartial, reading, resLines, resVal,
                   resHasUntil, resPartial, resEnded, events, hasLast, lastAt,
                   lastText, ended, endReason, cmdStopNeeded, untilSawRead,
                   untilDelayed, tieSaw, finalDropped, logVars>>

AgentStop ==
    /\ ~ended
    /\ ended' = TRUE /\ endReason' = "stop"
    /\ cmd' = IF cmd = "running" THEN "stopped" ELSE cmd
    /\ cmdStopNeeded' = FALSE
    /\ IF Mode = "mutant_stop_sends_end"
          THEN /\ events' = events + 1
               /\ reportQueue' = reportQueue + 1
          ELSE /\ events' = events
               /\ reportQueue' = reportQueue
    /\ UNCHANGED <<now, printed, pendingLines, pendingVal, pendingHasUntil,
                   pendingPartial, bufPartial, reading, resLines, resVal,
                   resHasUntil, resPartial, resEnded, msgQueue, hasLast, lastAt,
                   lastText, untilSawRead, untilDelayed, tieSaw, finalDropped,
                   logVars>>

GapDue == Mode = "mutant_ignore_gap" \/ ~hasLast \/ now - lastAt >= Gap

WantsRead ==
    \/ pendingLines > 0
    \/ pendingPartial = 1
    \/ latchedMatch # 0
    \/ logErr = "unseen"
    \/ (cmd # "running" /\ (~ended \/ Mode = "mutant_event_after_end"))
    \/ (Mode = "mutant_wake_quiet" /\ cmd = "running")

Read ==
    /\ ~reading /\ WantsRead
    /\ (~ended \/ Mode = "mutant_event_after_end")
    /\ endReason # "stop"
    /\ reading' = TRUE
    /\ resLines' = IF latchedMatch # 0 /\ pendingLines = 0 THEN 1 ELSE pendingLines
    /\ resVal' = IF latchedMatch # 0 THEN latchedMatch ELSE pendingVal
    /\ resHasUntil' = (latchedMatch # 0 \/ pendingHasUntil)
    /\ resPartial' = pendingPartial
    /\ resEnded' = (cmd # "running")
    /\ pendingLines' = 0 /\ pendingVal' = 0
    /\ pendingHasUntil' = FALSE /\ pendingPartial' = 0
    /\ logWrites' = IF Mode = "mutant_poll_double_log" /\ (pendingLines > 0 \/ pendingPartial = 1) /\ logWrites < MaxLines + 2
                       THEN logWrites + 1 ELSE logWrites
    /\ UNCHANGED <<cmd, now, printed, bufPartial, msgQueue, reportQueue, events,
                   hasLast, lastAt, lastText, ended, endReason, cmdStopNeeded,
                   untilSawRead, untilDelayed, tieSaw, finalDropped,
                   latchedMatch, storageSlow, logQueue, logErr>>

\* Deferred/cancelled poll reservation (e.g. ingest OOM -> cancelDelivery):
\* returns preview to pending without losing latchedMatch or double-logging.
ReadCancel ==
    /\ reading /\ endReason # "stop"
    /\ reading' = FALSE
    /\ pendingLines' = IF pendingLines + resLines <= MaxLines THEN pendingLines + resLines ELSE MaxLines
    /\ pendingVal' = IF pendingVal = 0 THEN resVal ELSE IF resVal = 0 \/ pendingVal = resVal THEN pendingVal ELSE 3
    /\ pendingHasUntil' = (pendingHasUntil \/ resHasUntil)
    /\ pendingPartial' = IF pendingPartial = 1 \/ resPartial = 1 THEN 1 ELSE 0
    /\ resLines' = 0 /\ resVal' = 0 /\ resHasUntil' = FALSE /\ resPartial' = 0 /\ resEnded' = FALSE
    /\ latchedMatch' = IF Mode = "mutant_cancel_drops_match" THEN 0 ELSE latchedMatch
    /\ UNCHANGED <<cmd, now, printed, bufPartial, msgQueue, reportQueue, events,
                   hasLast, lastAt, lastText, ended, endReason, cmdStopNeeded,
                   untilSawRead, untilDelayed, tieSaw, finalDropped,
                   logWrites, storageSlow, logQueue, logErr>>

IngestCancelledByStop ==
    /\ reading /\ endReason = "stop"
    /\ reading' = FALSE /\ resLines' = 0 /\ resVal' = 0
    /\ resHasUntil' = FALSE /\ resPartial' = 0 /\ resEnded' = FALSE
    /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                   pendingPartial, bufPartial, msgQueue, reportQueue, events,
                   hasLast, lastAt, lastText, ended, endReason, cmdStopNeeded,
                   untilSawRead, untilDelayed, tieSaw, finalDropped, logVars>>

UntilActive(clipped, gapFalseUntil) ==
    /\ Mode # "current_no_until"
    /\ IF Mode = "mutant_until_gap_false" THEN (resHasUntil \/ gapFalseUntil)
       ELSE IF Mode = "mutant_until_skip_clipped" THEN (resHasUntil /\ ~clipped)
       ELSE resHasUntil

IsRepeat == /\ ~resEnded /\ Mode # "mutant_no_dedupe"
            /\ resVal \in 1..2 /\ resVal = lastText

\* A non-empty reservation may carry a display-only synthetic gap (`clipped`)
\* whose marker or adjacent cut fragments look like `until` (`gapFalseUntil`).
Ingest == \E clipped \in BOOLEAN, gapFalseUntil \in BOOLEAN :
    /\ reading /\ endReason # "stop"
    /\ (gapFalseUntil => clipped)
    /\ (clipped => (resLines > 0 \/ resPartial = 1 \/ resEnded))
    /\ reading' = FALSE /\ resLines' = 0 /\ resVal' = 0
    /\ resHasUntil' = FALSE /\ resPartial' = 0 /\ resEnded' = FALSE
    /\ SurfaceLogErr
    /\ UNCHANGED <<latchedMatch, logWrites, storageSlow, logQueue>>
    /\ LET nextBufPartial == IF resEnded THEN 0 ELSE IF resPartial = 1 THEN 1 ELSE IF resLines > 0 \/ clipped THEN 0 ELSE bufPartial
           untilHits == UntilActive(clipped, gapFalseUntil) /\ ~(Mode = "mutant_until_deduped" /\ IsRepeat)
           untilBlocked == untilHits /\ Mode = "mutant_until_waits_gap" /\ ~GapDue /\ ~resEnded
           isTie == untilHits /\ ~untilBlocked /\ (events + 1 >= MaxEvents)
           queueFull == msgQueue >= QueueCap
       IN
       IF untilBlocked THEN
           /\ untilDelayed' = TRUE
           /\ bufPartial' = nextBufPartial
           /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                          pendingPartial, msgQueue, reportQueue, events, hasLast,
                          lastAt, lastText, ended, endReason, cmdStopNeeded,
                          untilSawRead, tieSaw, finalDropped>>
       ELSE IF untilHits THEN
           /\ untilSawRead' = (untilSawRead \/ resHasUntil)
           /\ tieSaw' = (tieSaw \/ isTie)
           /\ IF Mode = "mutant_drop_final_on_full" /\ queueFull THEN
                  /\ finalDropped' = TRUE
                  /\ ended' = TRUE
                  /\ endReason' = "until"
                  /\ cmdStopNeeded' = (cmd = "running")
                  /\ bufPartial' = 0
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal,
                                 pendingHasUntil, pendingPartial, msgQueue,
                                 reportQueue, events, hasLast, lastAt, lastText,
                                 untilDelayed>>
              ELSE
                  /\ events' = events + 1
                  /\ reportQueue' = reportQueue + 1
                  /\ ended' = TRUE
                  /\ endReason' = IF isTie /\ Mode = "mutant_tie_wrong" THEN "limit" ELSE "until"
                  /\ cmdStopNeeded' = (cmd = "running")
                  /\ hasLast' = TRUE /\ lastAt' = now /\ lastText' = resVal
                  /\ bufPartial' = 0
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal,
                                 pendingHasUntil, pendingPartial, msgQueue,
                                 untilDelayed, finalDropped>>
       ELSE IF resHasUntil /\ Mode = "mutant_until_deduped" /\ IsRepeat THEN
           /\ untilSawRead' = TRUE
           /\ hasLast' = TRUE /\ lastAt' = now
           /\ bufPartial' = nextBufPartial
           /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                          pendingPartial, msgQueue, reportQueue, events, lastText,
                          ended, endReason, cmdStopNeeded, untilDelayed, tieSaw,
                          finalDropped>>
       ELSE IF resHasUntil /\ (Mode = "current_no_until" \/ (Mode = "mutant_until_skip_clipped" /\ clipped)) THEN
           /\ untilSawRead' = TRUE
           /\ bufPartial' = nextBufPartial
           /\ IF ~resEnded /\ ~GapDue THEN
                  UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                              pendingPartial, msgQueue, reportQueue, events, hasLast,
                              lastAt, lastText, ended, endReason, cmdStopNeeded,
                              untilDelayed, tieSaw, finalDropped>>
              ELSE IF IsRepeat THEN
                  /\ hasLast' = TRUE /\ lastAt' = now
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                                 pendingPartial, msgQueue, reportQueue, events, lastText,
                                 ended, endReason, cmdStopNeeded, untilDelayed, tieSaw,
                                 finalDropped>>
              ELSE IF resEnded THEN
                  /\ events' = events + 1
                  /\ reportQueue' = reportQueue + 1
                  /\ ended' = TRUE /\ endReason' = "command"
                  /\ hasLast' = TRUE /\ lastAt' = now /\ lastText' = resVal
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                                 pendingPartial, msgQueue, cmdStopNeeded, untilDelayed,
                                 tieSaw, finalDropped>>
              ELSE IF queueFull THEN
                  /\ hasLast' = TRUE /\ lastAt' = now
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                                 pendingPartial, msgQueue, reportQueue, events, lastText,
                                 ended, endReason, cmdStopNeeded, untilDelayed, tieSaw,
                                 finalDropped>>
              ELSE
                  /\ events' = events + 1
                  /\ msgQueue' = msgQueue + 1
                  /\ hasLast' = TRUE /\ lastAt' = now /\ lastText' = resVal
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                                 pendingPartial, reportQueue, ended, endReason,
                                 cmdStopNeeded, untilDelayed, tieSaw, finalDropped>>
       ELSE IF resEnded THEN
           /\ IF Mode = "mutant_drop_final_on_full" /\ queueFull THEN
                  /\ finalDropped' = TRUE
                  /\ ended' = TRUE /\ endReason' = "command"
                  /\ bufPartial' = 0
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal,
                                 pendingHasUntil, pendingPartial, msgQueue,
                                 reportQueue, events, hasLast, lastAt, lastText,
                                 cmdStopNeeded, untilSawRead, untilDelayed, tieSaw>>
              ELSE
                  /\ events' = events + 1
                  /\ reportQueue' = reportQueue + 1
                  /\ ended' = TRUE /\ endReason' = "command"
                  /\ hasLast' = TRUE /\ lastAt' = now /\ lastText' = resVal
                  /\ bufPartial' = 0
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal,
                                 pendingHasUntil, pendingPartial, msgQueue,
                                 cmdStopNeeded, untilSawRead, untilDelayed, tieSaw,
                                 finalDropped>>
       ELSE IF (resLines = 0 /\ Mode # "mutant_wake_quiet"
                /\ ~(Mode = "mutant_wake_fragment" /\ resPartial = 1)) \/ ~GapDue THEN
           /\ bufPartial' = nextBufPartial
           /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                          pendingPartial, msgQueue, reportQueue, events, hasLast,
                          lastAt, lastText, ended, endReason, cmdStopNeeded,
                          untilSawRead, untilDelayed, tieSaw, finalDropped>>
       ELSE IF IsRepeat THEN
           /\ hasLast' = TRUE /\ lastAt' = now
           /\ bufPartial' = nextBufPartial
           /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal, pendingHasUntil,
                          pendingPartial, msgQueue, reportQueue, events, lastText,
                          ended, endReason, cmdStopNeeded, untilSawRead,
                          untilDelayed, tieSaw, finalDropped>>
       ELSE
           /\ LET hitsCap == /\ Mode \notin {"current_no_cap", "mutant_cap_missed"}
                             /\ (events + 1 >= MaxEvents)
              IN
              IF hitsCap THEN
                  /\ events' = events + 1
                  /\ reportQueue' = reportQueue + 1
                  /\ ended' = TRUE /\ endReason' = "limit"
                  /\ cmdStopNeeded' = (cmd = "running")
                  /\ hasLast' = TRUE /\ lastAt' = now /\ lastText' = resVal
                  /\ bufPartial' = 0
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal,
                                 pendingHasUntil, pendingPartial, msgQueue,
                                 untilSawRead, untilDelayed, tieSaw, finalDropped>>
              ELSE IF queueFull /\ Mode # "mutant_post_when_full" THEN
                  \* Worker `.message` queue is full: drop ordinary event cleanly,
                  \* keep subagents unblocked, and do not count toward MaxEvents.
                  /\ hasLast' = TRUE /\ lastAt' = now
                  /\ bufPartial' = nextBufPartial
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal,
                                 pendingHasUntil, pendingPartial, msgQueue,
                                 reportQueue, events, lastText, ended, endReason,
                                 cmdStopNeeded, untilSawRead, untilDelayed, tieSaw,
                                 finalDropped>>
              ELSE
                  /\ events' = events + 1
                  /\ msgQueue' = msgQueue + 1
                  /\ hasLast' = TRUE /\ lastAt' = now /\ lastText' = resVal
                  /\ bufPartial' = nextBufPartial
                  /\ UNCHANGED <<cmd, now, printed, pendingLines, pendingVal,
                                 pendingHasUntil, pendingPartial, reportQueue,
                                 ended, endReason, cmdStopNeeded, untilSawRead,
                                 untilDelayed, tieSaw, finalDropped>>

Next ==
    \/ PrintNormal \/ PrintUntil \/ PrintSplitFirst \/ PrintSplitSecond
    \/ ClipPreview \/ ToggleSlowStorage
    \/ Exit \/ BgStop \/ Tick \/ SubagentMsg \/ TakeMail \/ AgentStop
    \/ Read \/ ReadCancel \/ IngestCancelledByStop \/ Ingest

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ cmd \in {"running", "exited", "stopped"}
    /\ now \in 0..MaxTicks /\ printed \in 0..MaxLines
    /\ pendingLines \in 0..MaxLines /\ pendingPartial \in 0..1 /\ bufPartial \in 0..1
    /\ reading \in BOOLEAN /\ ended \in BOOLEAN
    /\ endReason \in {"none", "until", "limit", "command", "stop"}
    /\ msgQueue \in 0..(QueueCap + 2)
    /\ latchedMatch \in 0..2 /\ logWrites \in 0..(MaxLines + 2)
    /\ storageSlow \in BOOLEAN /\ logQueue \in 0..2
    /\ logErr \in {"none", "unseen", "shown", "spammed"}

\* Worker `.message` queue never exceeds QueueCap.
QueueCapped == msgQueue <= QueueCap

\* A monitor never emits more than MaxEvents events.
EventCapHeld == events <= MaxEvents

\* Reading an `until` line ends the monitor immediately (not deduped, not delayed).
UntilEnds == untilSawRead => ended
UntilNotDelayed == ~untilDelayed

\* When `until` matches on the MaxEvents-th event, `until` wins over `limit`.
UntilWinsTie == tieSaw => endReason \in {"until", "stop"}

\* Terminal events (`until`, MaxEvents, command exit) are never dropped on QueueFull.
FinalNeverDropped == ~finalDropped

\* A running non-until event respects Gap.
GapKept == [][ (events' > events /\ ~resEnded /\ ~resHasUntil /\ endReason' # "stop")
               => (~hasLast \/ now - lastAt >= Gap) ]_vars

\* A quiet running command emits no event.
NoQuietWake == [][ (events' > events /\ endReason' # "stop") => (resLines > 0 \/ resEnded) ]_vars

\* A running non-until event never repeats the last event's text.
NoRepeatWake == [][ (events' > events /\ ~resEnded /\ ~resHasUntil /\ hasLast /\ lastText' \in 1..2 /\ endReason' # "stop")
                    => lastText' # lastText ]_vars

\* Once ended, no further event is emitted.
EndIsLast == [][ ended => events' = events ]_vars

\* Agent stop never emits an event.
StopSilent == [][ (endReason # "stop" /\ endReason' = "stop") => events' = events ]_vars

\* Only a real complete `until` line (never a synthetic gap marker or fragments
\* cut against a gap on clipped output) may end the monitor for `until`.
UntilMatchesRealLine ==
    [][ (endReason # "until" /\ endReason' = "until") => resHasUntil ]_vars

\* Direct capture ahead of preview never double-writes on poll retries.
NoDoubleLogWrite == logWrites <= printed

\* Slow storage stalls the worker (OS pipe backpressure), never growing a log queue.
BackpressureBounded == logQueue = 0

\* Log write failures are surfaced once (never lost silently and never spammed).
LogFailureVisibleOnce ==
    /\ logErr # "spammed"
    /\ (ended /\ endReason # "stop" => logErr # "unseen")

\* First whole `until` match stays latched across later lines, preview clipping,
\* and poll cancellation/retry until committed or stopped.
FirstMatchKept ==
    [][ (latchedMatch # 0 /\ ~ended /\ endReason' # "stop")
        => (latchedMatch' = latchedMatch
            /\ (endReason' = "until" => lastText' = latchedMatch)) ]_vars
=============================================================================
