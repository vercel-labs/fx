------------------------- MODULE MonitorSchedule -------------------------
(***************************************************************************)
(* Formal model of scheduled monitors (`every` + `command`) and reminders  *)
(* (`every` + `prompt`) in fx:                                             *)
(*   - First run of a scheduled command starts immediately at `start`:     *)
(*     succeeding run sets baseline silently; failing run sets baseline    *)
(*     and emits an event; `until` is checked on the first run too.        *)
(*   - Subsequent runs wake the agent only when output or exit code        *)
(*     differs from the last completed non-timeout run.                    *)
(*   - 60s timeout stops the run, emits one timeout event, and NEVER       *)
(*     becomes the baseline.                                               *)
(*   - No overlapping runs: a due tick while a run is in flight skips      *)
(*     launching a new run and advances `nextRun` strictly past `now`.     *)
(*   - Sleep/wake jump spanning multiple intervals fires at most once      *)
(*     (never bursts catch-up runs).                                       *)
(*   - Re-authorization check before every scheduled run after the first   *)
(*     (and before every reminder firing): if policy denies, sandbox       *)
(*     placement changed, or shell startup files changed, the schedule     *)
(*     stops and emits one terminal `.report`.                             *)
(*   - Reminders start firing one interval after `start`, skip `until`     *)
(*     and repeat suppression, and end at 100 events (`.report`).          *)
(*   - Queue-full (64 `.message` cap): skips ordinary `.message` without   *)
(*     losing terminal `.report` (`until`, 100th event, policy denial)     *)
(*     and without corrupting baseline.                                    *)
(***************************************************************************)

EXTENDS Integers, Sequences

CONSTANT Mode \* "design" or one of 7 planted mutants

MaxEvents == 3
Interval == 2
MaxTime == 8

Kinds == {"cmd", "reminder"}
Baselines == {"none", "ok_a", "ok_b", "fail_a", "fail_b", "timeout"}
RunOutcomes == {"ok_a", "ok_b", "fail_a", "fail_b", "timeout"}
EndReasons == {"none", "until", "event_limit", "policy_denied", "stopped"}

VARIABLES
    kind,
    active,
    events,
    now,
    nextRun,
    running,
    firstDone,
    baseline,
    policyRevoked,
    queueFull,
    messages,
    reports,
    endedReason,
    overlapViolated,
    timeoutSetBaseline,
    ranAfterRevoke,
    firstOkEmitted,
    droppedTerminal,
    sleepBurst,
    reminderSuppressed,
    lastEventWasReminder

vars == <<
    kind, active, events, now, nextRun, running, firstDone, baseline,
    policyRevoked, queueFull, messages, reports, endedReason,
    overlapViolated, timeoutSetBaseline, ranAfterRevoke, firstOkEmitted,
    droppedTerminal, sleepBurst, reminderSuppressed, lastEventWasReminder
>>

TypeOK ==
    /\ kind \in Kinds
    /\ active \in BOOLEAN
    /\ events \in 0..MaxEvents
    /\ now \in 0..MaxTime
    /\ nextRun \in 0..(MaxTime + Interval)
    /\ running \in BOOLEAN
    /\ firstDone \in BOOLEAN
    /\ baseline \in Baselines
    /\ policyRevoked \in BOOLEAN
    /\ queueFull \in BOOLEAN
    /\ messages \in 0..MaxEvents
    /\ reports \in 0..1
    /\ endedReason \in EndReasons
    /\ overlapViolated \in BOOLEAN
    /\ timeoutSetBaseline \in BOOLEAN
    /\ ranAfterRevoke \in BOOLEAN
    /\ firstOkEmitted \in BOOLEAN
    /\ droppedTerminal \in BOOLEAN
    /\ sleepBurst \in BOOLEAN
    /\ reminderSuppressed \in BOOLEAN
    /\ lastEventWasReminder \in BOOLEAN

\* `start` for a scheduled command begins its first run immediately at t = 0
\* (`running = TRUE`, `nextRun = Interval`); `start` for a reminder schedules
\* its first firing one interval later (`running = FALSE`, `nextRun = Interval`).
Init ==
    /\ kind \in Kinds
    /\ active = TRUE
    /\ events = 0
    /\ now = 0
    /\ nextRun = Interval
    /\ running = (kind = "cmd")
    /\ firstDone = FALSE
    /\ baseline = "none"
    /\ policyRevoked = FALSE
    /\ queueFull \in BOOLEAN
    /\ messages = 0
    /\ reports = 0
    /\ endedReason = "none"
    /\ overlapViolated = FALSE
    /\ timeoutSetBaseline = FALSE
    /\ ranAfterRevoke = FALSE
    /\ firstOkEmitted = FALSE
    /\ droppedTerminal = FALSE
    /\ sleepBurst = FALSE
    /\ reminderSuppressed = FALSE
    /\ lastEventWasReminder = FALSE

\* Next scheduled run time strictly after `now` (coalesces sleep/wake gaps).
AdvanceNext(curNow, curNext) ==
    IF Mode = "mutant_burst_after_sleep"
    THEN curNext + Interval
    ELSE curNow + Interval

\* Clock advances by 1 tick, or jumps across multiple intervals (Mac sleep/wake).
ClockAdvance ==
    /\ active
    /\ \E nextNow \in (now + 1)..MaxTime :
        /\ now' = nextNow
        /\ UNCHANGED <<kind, active, events, nextRun, running, firstDone, baseline,
                       policyRevoked, queueFull, messages, reports, endedReason,
                       overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                       firstOkEmitted, droppedTerminal, sleepBurst,
                       reminderSuppressed, lastEventWasReminder>>

\* A deny rule is added, sandbox placement changes, or shell startup files change.
RevokePolicy ==
    /\ active
    /\ ~policyRevoked
    /\ policyRevoked' = TRUE
    /\ UNCHANGED <<kind, active, events, now, nextRun, running, firstDone, baseline,
                   queueFull, messages, reports, endedReason,
                   overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                   firstOkEmitted, droppedTerminal, sleepBurst,
                   reminderSuppressed, lastEventWasReminder>>

ToggleQueue ==
    /\ active
    /\ queueFull' = ~queueFull
    /\ UNCHANGED <<kind, active, events, now, nextRun, running, firstDone, baseline,
                   policyRevoked, messages, reports, endedReason,
                   overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                   firstOkEmitted, droppedTerminal, sleepBurst,
                   reminderSuppressed, lastEventWasReminder>>

\* Timer tick when `now >= nextRun`.
DueTick ==
    /\ active
    /\ now >= nextRun
    /\ LET newNext == AdvanceNext(now, nextRun)
           burst == newNext <= now
       IN
       IF kind = "cmd" THEN
           IF running THEN
               IF Mode = "mutant_overlap_allowed" THEN
                   /\ overlapViolated' = TRUE
                   /\ nextRun' = newNext
                   /\ sleepBurst' = (sleepBurst \/ burst)
                   /\ UNCHANGED <<kind, active, events, now, running, firstDone, baseline,
                                  policyRevoked, queueFull, messages, reports, endedReason,
                                  timeoutSetBaseline, ranAfterRevoke, firstOkEmitted,
                                  droppedTerminal, reminderSuppressed, lastEventWasReminder>>
               ELSE
                   \* Skip overlapping launch; advance nextRun strictly past now.
                   /\ nextRun' = newNext
                   /\ sleepBurst' = (sleepBurst \/ burst)
                   /\ UNCHANGED <<kind, active, events, now, running, firstDone, baseline,
                                  policyRevoked, queueFull, messages, reports, endedReason,
                                  overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                                  firstOkEmitted, droppedTerminal, reminderSuppressed,
                                  lastEventWasReminder>>
           ELSE IF policyRevoked /\ Mode # "mutant_skip_policy_recheck" THEN
               \* Policy denied / placement changed / shell epoch changed: end with `.report`.
               /\ active' = FALSE
               /\ endedReason' = "policy_denied"
               /\ reports' = reports + 1
               /\ UNCHANGED <<kind, events, now, nextRun, running, firstDone, baseline,
                              policyRevoked, queueFull, messages,
                              overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                              firstOkEmitted, droppedTerminal, sleepBurst,
                              reminderSuppressed, lastEventWasReminder>>
           ELSE
               \* Start fresh bounded 60s run.
               /\ running' = TRUE
               /\ nextRun' = newNext
               /\ sleepBurst' = (sleepBurst \/ burst)
               /\ ranAfterRevoke' = (ranAfterRevoke \/ policyRevoked)
               /\ UNCHANGED <<kind, active, events, now, firstDone, baseline,
                              policyRevoked, queueFull, messages, reports, endedReason,
                              overlapViolated, timeoutSetBaseline, firstOkEmitted,
                              droppedTerminal, reminderSuppressed, lastEventWasReminder>>
       ELSE
           \* Reminder firing
           IF policyRevoked /\ Mode # "mutant_skip_policy_recheck" THEN
               /\ active' = FALSE
               /\ endedReason' = "policy_denied"
               /\ reports' = reports + 1
               /\ UNCHANGED <<kind, events, now, nextRun, running, firstDone, baseline,
                              policyRevoked, queueFull, messages,
                              overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                              firstOkEmitted, droppedTerminal, sleepBurst,
                              reminderSuppressed, lastEventWasReminder>>
           ELSE IF Mode = "mutant_reminder_dedup" /\ lastEventWasReminder THEN
               \* Buggy repeat suppression on reminders
               /\ reminderSuppressed' = TRUE
               /\ nextRun' = newNext
               /\ sleepBurst' = (sleepBurst \/ burst)
               /\ UNCHANGED <<kind, active, events, now, running, firstDone, baseline,
                              policyRevoked, queueFull, messages, reports, endedReason,
                              overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                              firstOkEmitted, droppedTerminal, lastEventWasReminder>>
           ELSE IF events + 1 = MaxEvents THEN
               \* 100th event: terminal `.report`, never blocked by queueFull.
               /\ active' = FALSE
               /\ events' = MaxEvents
               /\ reports' = reports + 1
               /\ endedReason' = "event_limit"
               /\ lastEventWasReminder' = TRUE
               /\ ranAfterRevoke' = (ranAfterRevoke \/ policyRevoked)
               /\ UNCHANGED <<kind, now, nextRun, running, firstDone, baseline,
                              policyRevoked, queueFull, messages,
                              overlapViolated, timeoutSetBaseline, firstOkEmitted,
                              droppedTerminal, sleepBurst, reminderSuppressed>>
           ELSE IF queueFull THEN
               \* Queue full on ordinary reminder: skip without incrementing events.
               /\ nextRun' = newNext
               /\ sleepBurst' = (sleepBurst \/ burst)
               /\ ranAfterRevoke' = (ranAfterRevoke \/ policyRevoked)
               /\ UNCHANGED <<kind, active, events, now, running, firstDone, baseline,
                              policyRevoked, queueFull, messages, reports, endedReason,
                              overlapViolated, timeoutSetBaseline, firstOkEmitted,
                              droppedTerminal, reminderSuppressed, lastEventWasReminder>>
           ELSE
               /\ events' = events + 1
               /\ messages' = messages + 1
               /\ nextRun' = newNext
               /\ sleepBurst' = (sleepBurst \/ burst)
               /\ lastEventWasReminder' = TRUE
               /\ ranAfterRevoke' = (ranAfterRevoke \/ policyRevoked)
               /\ UNCHANGED <<kind, active, now, running, firstDone, baseline,
                              policyRevoked, queueFull, reports, endedReason,
                              overlapViolated, timeoutSetBaseline, firstOkEmitted,
                              droppedTerminal, reminderSuppressed>>

\* A scheduled command run completes (with an outcome and whether `until` matched).
CompleteCmdRun ==
    /\ active
    /\ kind = "cmd"
    /\ running
    /\ \E outcome \in RunOutcomes, matchedUntil \in BOOLEAN :
        /\ running' = FALSE
        /\ IF outcome = "timeout" THEN
               \* 60s timeout: emits one event, NEVER becomes baseline.
               LET newBaseline == IF Mode = "mutant_timeout_sets_baseline" THEN "timeout" ELSE baseline
                   corrupted == (Mode = "mutant_timeout_sets_baseline")
               IN
               IF events + 1 = MaxEvents THEN
                   /\ active' = FALSE
                   /\ events' = MaxEvents
                   /\ reports' = reports + 1
                   /\ endedReason' = "event_limit"
                   /\ baseline' = newBaseline
                   /\ timeoutSetBaseline' = (timeoutSetBaseline \/ corrupted)
                   /\ UNCHANGED <<kind, now, nextRun, firstDone, policyRevoked, queueFull,
                                  messages, overlapViolated, ranAfterRevoke, firstOkEmitted,
                                  droppedTerminal, sleepBurst, reminderSuppressed, lastEventWasReminder>>
               ELSE IF queueFull THEN
                   /\ baseline' = newBaseline
                   /\ timeoutSetBaseline' = (timeoutSetBaseline \/ corrupted)
                   /\ UNCHANGED <<kind, active, events, now, nextRun, firstDone, policyRevoked,
                                  queueFull, messages, reports, endedReason,
                                  overlapViolated, ranAfterRevoke, firstOkEmitted,
                                  droppedTerminal, sleepBurst, reminderSuppressed, lastEventWasReminder>>
               ELSE
                   /\ events' = events + 1
                   /\ messages' = messages + 1
                   /\ baseline' = newBaseline
                   /\ timeoutSetBaseline' = (timeoutSetBaseline \/ corrupted)
                   /\ UNCHANGED <<kind, active, now, nextRun, firstDone, policyRevoked,
                                  queueFull, reports, endedReason,
                                  overlapViolated, ranAfterRevoke, firstOkEmitted,
                                  droppedTerminal, sleepBurst, reminderSuppressed, lastEventWasReminder>>
           ELSE IF matchedUntil THEN
               \* `until` matched (even on the first run, and beats 100th-event tie).
               IF Mode = "mutant_drop_until_on_queue_full" /\ queueFull THEN
                   /\ droppedTerminal' = TRUE
                   /\ UNCHANGED <<kind, active, events, now, nextRun, firstDone, baseline,
                                  policyRevoked, queueFull, messages, reports, endedReason,
                                  overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                                  firstOkEmitted, sleepBurst, reminderSuppressed, lastEventWasReminder>>
               ELSE
                   /\ active' = FALSE
                   /\ events' = events + 1
                   /\ reports' = reports + 1
                   /\ endedReason' = "until"
                   /\ UNCHANGED <<kind, now, nextRun, firstDone, baseline, policyRevoked,
                                  queueFull, messages, overlapViolated, timeoutSetBaseline,
                                  ranAfterRevoke, firstOkEmitted, droppedTerminal, sleepBurst,
                                  reminderSuppressed, lastEventWasReminder>>
           ELSE IF ~firstDone THEN
               \* First completed non-timeout run sets baseline.
               IF outcome \in {"ok_a", "ok_b"} THEN
                   IF Mode = "mutant_first_ok_emits" /\ ~queueFull THEN
                       /\ firstDone' = TRUE
                       /\ baseline' = outcome
                       /\ firstOkEmitted' = TRUE
                       /\ events' = events + 1
                       /\ messages' = messages + 1
                       /\ UNCHANGED <<kind, active, now, nextRun, policyRevoked, queueFull,
                                      reports, endedReason, overlapViolated, timeoutSetBaseline,
                                      ranAfterRevoke, droppedTerminal, sleepBurst,
                                      reminderSuppressed, lastEventWasReminder>>
                   ELSE
                       \* Succeeding first run: silent baseline.
                       /\ firstDone' = TRUE
                       /\ baseline' = outcome
                       /\ UNCHANGED <<kind, active, events, now, nextRun, policyRevoked, queueFull,
                                      messages, reports, endedReason, overlapViolated,
                                      timeoutSetBaseline, ranAfterRevoke, firstOkEmitted,
                                      droppedTerminal, sleepBurst, reminderSuppressed, lastEventWasReminder>>
               ELSE
                   \* Failing first run: IS an event!
                   IF events + 1 = MaxEvents THEN
                       /\ active' = FALSE
                       /\ firstDone' = TRUE
                       /\ baseline' = outcome
                       /\ events' = MaxEvents
                       /\ reports' = reports + 1
                       /\ endedReason' = "event_limit"
                       /\ UNCHANGED <<kind, now, nextRun, policyRevoked, queueFull, messages,
                                      overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                                      firstOkEmitted, droppedTerminal, sleepBurst,
                                      reminderSuppressed, lastEventWasReminder>>
                   ELSE IF queueFull THEN
                       \* Leave baseline unset so the failure is not silently swallowed.
                       /\ UNCHANGED <<kind, active, events, now, nextRun, firstDone, baseline,
                                      policyRevoked, queueFull, messages, reports, endedReason,
                                      overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                                      firstOkEmitted, droppedTerminal, sleepBurst,
                                      reminderSuppressed, lastEventWasReminder>>
                   ELSE
                       /\ firstDone' = TRUE
                       /\ baseline' = outcome
                       /\ events' = events + 1
                       /\ messages' = messages + 1
                       /\ UNCHANGED <<kind, active, now, nextRun, policyRevoked, queueFull,
                                      reports, endedReason, overlapViolated, timeoutSetBaseline,
                                      ranAfterRevoke, firstOkEmitted, droppedTerminal, sleepBurst,
                                      reminderSuppressed, lastEventWasReminder>>
           ELSE
               \* Subsequent non-timeout run: wake only if output or exit code changed.
               IF outcome = baseline THEN
                   /\ UNCHANGED <<kind, active, events, now, nextRun, firstDone, baseline,
                                  policyRevoked, queueFull, messages, reports, endedReason,
                                  overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                                  firstOkEmitted, droppedTerminal, sleepBurst,
                                  reminderSuppressed, lastEventWasReminder>>
               ELSE IF events + 1 = MaxEvents THEN
                   /\ active' = FALSE
                   /\ baseline' = outcome
                   /\ events' = MaxEvents
                   /\ reports' = reports + 1
                   /\ endedReason' = "event_limit"
                   /\ UNCHANGED <<kind, now, nextRun, firstDone, policyRevoked, queueFull,
                                  messages, overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                                  firstOkEmitted, droppedTerminal, sleepBurst,
                                  reminderSuppressed, lastEventWasReminder>>
               ELSE IF queueFull THEN
                   \* Do not advance baseline when queue is full, so the change isn't lost.
                   /\ UNCHANGED <<kind, active, events, now, nextRun, firstDone, baseline,
                                  policyRevoked, queueFull, messages, reports, endedReason,
                                  overlapViolated, timeoutSetBaseline, ranAfterRevoke,
                                  firstOkEmitted, droppedTerminal, sleepBurst,
                                  reminderSuppressed, lastEventWasReminder>>
               ELSE
                   /\ baseline' = outcome
                   /\ events' = events + 1
                   /\ messages' = messages + 1
                   /\ UNCHANGED <<kind, active, now, nextRun, firstDone, policyRevoked,
                                  queueFull, reports, endedReason, overlapViolated,
                                  timeoutSetBaseline, ranAfterRevoke, firstOkEmitted,
                                  droppedTerminal, sleepBurst, reminderSuppressed, lastEventWasReminder>>

\* Explicit stop via `/monitor stop <id>` or agent `monitor stop`.
ExplicitStop ==
    /\ active
    /\ active' = FALSE
    /\ running' = FALSE
    /\ endedReason' = "stopped"
    /\ UNCHANGED <<kind, events, now, nextRun, firstDone, baseline, policyRevoked,
                   queueFull, messages, reports, overlapViolated, timeoutSetBaseline,
                   ranAfterRevoke, firstOkEmitted, droppedTerminal, sleepBurst,
                   reminderSuppressed, lastEventWasReminder>>

Done ==
    /\ ~active
    /\ UNCHANGED vars

Next ==
    \/ ClockAdvance
    \/ RevokePolicy
    \/ ToggleQueue
    \/ DueTick
    \/ CompleteCmdRun
    \/ ExplicitStop
    \/ Done

Spec == Init /\ [][Next]_vars

\* ---- Safety Invariants ----

EventsBounded ==
    events <= MaxEvents

MadeEqualsDelivered ==
    messages + reports = events + (IF endedReason = "policy_denied" THEN 1 ELSE 0)

SingleTerminalReport ==
    /\ reports <= 1
    /\ (endedReason \in {"until", "event_limit", "policy_denied"}) <=> (reports = 1)

NoActiveAfterEnd ==
    endedReason # "none" => (~active /\ ~running)

NoOverlapAndNoReminderProcess ==
    /\ ~overlapViolated
    /\ (kind = "reminder" => ~running)
    /\ (~active => ~running)

TimeoutNeverSetsBaseline ==
    /\ ~timeoutSetBaseline
    /\ baseline # "timeout"
    /\ (~firstDone => baseline = "none")

NoRunAfterPolicyRevoked ==
    ~ranAfterRevoke

FirstRunOkSilent ==
    ~firstOkEmitted

NoDroppedTerminalOnQueueFull ==
    ~droppedTerminal

SingleCatchUpAfterSleep ==
    ~sleepBurst

ReminderNeverSuppressed ==
    ~reminderSuppressed

=============================================================================
