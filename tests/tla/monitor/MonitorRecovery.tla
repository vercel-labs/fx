------------------------- MODULE MonitorRecovery -------------------------
(***************************************************************************)
(* Monitor recovery from one atomic snapshot per session across close,     *)
(* crash, reopen, duplicate ticks, stop, delayed stale delivery, failed    *)
(* writes, permission and placement changes, and /fork (R3.3, R3.4, R3.5,  *)
(* R3.6, R4.1). An update restart is a close and a reopen.                 *)
(*                                                                         *)
(* Reopen restarts every saved monitor the person did not pause, with its  *)
(* progress and schedule position, in every permission mode, with no       *)
(* prompt and nothing sent to the agent: the model has no agent action. A  *)
(* monitor in flight at a crash restarts too: a stream starts again, and   *)
(* an interrupted scheduled run runs again when due. Only a deny that now  *)
(* applies (`policy = "deny"`: a configured or saved-session rule, or user *)
(* hooks that need a check) or a changed sandbox placement holds a monitor *)
(* ("held"); the next reopen or a Resume checks again. A monitor the       *)
(* person paused stays paused, and a stopped one never comes back.         *)
(*                                                                         *)
(* A saved monitor starts again only with fx's approval of that exact      *)
(* entry (`approved`): fx saves it beside the record when it admits a      *)
(* start, and a record alone, such as one a model wrote with a file tool   *)
(* (`ForgedRecord`), starts nothing by itself (finding /284). Only the     *)
(* person's Resume approves such a monitor (`approver`), and a start with  *)
(* the same definition replaces the held copy. A record fx cannot use (unreadable, newer version, or another   *)
(* session's) is "unreadable": it stays untouched on disk and starts       *)
(* nothing. An older unversioned record ("legacy") holds no approval: it   *)
(* starts nothing and stays untouched until fx starts a monitor of its     *)
(* own, whose record replaces it.                                          *)
(*                                                                         *)
(* Design = "design" models src/core/monitor/saved.zig and                 *)
(* src/core/app/app_monitor_runtime.zig. Design = "current" is the         *)
(* previous behavior: reopen kept a monitor paused in ask and auto mode,   *)
(* and kept work that was pending or in flight paused.                     *)
(***************************************************************************)

EXTENDS Naturals

CONSTANTS
    Design,         \* "current" or "design"
    Mutant,         \* "none" or a planted guard/transition defect
    AllowFailures,  \* BOOLEAN: FALSE for ideal simulation, TRUE otherwise
    MaxTime,        \* clock bound (e.g. 4 or 6)
    MaxGen          \* generation bound for stale-delivery tracking (e.g. 3 or 4)

Designs == {"current", "design"}

Mutants == {
    "none",
    "launch_before_record",
    "ack_stop_before_durable",
    "clobber_on_fail",
    "write_without_owner",
    "fork_restores",
    "run_denied",
    "restore_changed_placement",
    "hold_interrupted",
    "resume_asks",
    "unreadable_rewritten",
    "restore_unapproved",
    "unapproved_rewritten",
    "legacy_restores",
    "agent_resume_approves",
    "replace_approved",
    "reminder_fires_on_restore",
    "reopen_resumes_off",
    "accept_stale_delivery",
    "duplicate_check",
    "overdue_burst"
}

ASSUME /\ Design \in Designs
       /\ Mutant \in Mutants
       /\ AllowFailures \in BOOLEAN
       /\ MaxTime \in 4..8
       /\ MaxGen \in 2..5

Interval == 2
MaxSlots == 6

Sessions == {"none", "S1", "F"}
Owners == {"none", "p1", "p2"}
Policies == {"allow", "deny"}
PermissionModes == {"ask", "auto", "full"}
Places == {"local", "sandbox"}
Kinds == {"none", "stream", "sched", "reminder", "unreadable", "legacy"}
LiveKinds == {"none", "stream", "sched", "reminder"}
WatchStates == {"none", "pending", "active", "paused", "held", "stopping", "stopped"}
DiskWatchStates == WatchStates \ {"stopping"}
\* Who approved the saved monitor: fx's own start, the person's Resume, or
\* (only in a planted defect) an agent's tool call.
Approvers == {"none", "start", "person", "agent"}

EmptyState ==
    [kind |-> "none", watch |-> "none", inFlight |-> FALSE,
     nextDue |-> 0, slot |-> 0, place |-> "local", approved |-> FALSE,
     approver |-> "none"]

UnreadableState == [EmptyState EXCEPT !.kind = "unreadable", !.watch = "active"]

\* An older unversioned record of a running monitor: it holds no approval.
LegacyState == [EmptyState EXCEPT !.kind = "legacy", !.watch = "active"]

\* A valid running snapshot fx never approved.
ForgedRecord(p) == [EmptyState EXCEPT !.kind = "stream", !.watch = "active", !.place = p]

NoMsg == [gen |-> 0, slot |-> 0]

Inc2(n) == IF n < 2 THEN n + 1 ELSE 2
Inc10(n) == IF n < 10 THEN n + 1 ELSE 10

VARIABLES
    live,       \* volatile p1 runtime record
    disk,       \* durable S1 snapshot
    committed,  \* last snapshot S1's writes committed
    env,        \* environment: [owner, policy, mode, place, now]
    inTransit,  \* delayed completion/event message: [gen, slot]
    obs         \* observable execution/delivery counters

vars == <<live, disk, committed, env, inTransit, obs>>

StateSet ==
    [kind: Kinds, watch: DiskWatchStates, inFlight: BOOLEAN,
     nextDue: 0..(MaxTime + Interval), slot: 0..MaxSlots, place: Places,
     approved: BOOLEAN, approver: Approvers]

TypeOK ==
    /\ live \in [sess: Sessions, needsReconcile: BOOLEAN, kind: LiveKinds,
                 watch: WatchStates, inFlight: BOOLEAN,
                 nextDue: 0..(MaxTime + Interval), slot: 0..MaxSlots,
                 gen: 0..MaxGen, stopAcked: BOOLEAN]
    /\ disk \in StateSet
    /\ committed \in StateSet
    /\ env \in [owner: Owners, policy: Policies, mode: PermissionModes,
                place: Places, now: 0..MaxTime]
    /\ inTransit \in [gen: 0..MaxGen, slot: 0..MaxSlots]
    /\ obs \in [activeRuns: 0..2, events: 0..10, reminderEvents: 0..10,
                lastAcceptedGen: 0..MaxGen, slotDeliveries: 0..2]

ClearLive(s) ==
    [live EXCEPT !.sess = s, !.needsReconcile = (s = "S1"), !.kind = "none",
                 !.watch = "none", !.inFlight = FALSE, !.nextDue = 0,
                 !.slot = 0, !.stopAcked = FALSE]

Init ==
    \E policy \in Policies, mode \in PermissionModes, place \in Places :
    \E initDisk \in {EmptyState, UnreadableState, LegacyState, ForgedRecord(place)} :
        /\ live = [sess |-> "none", needsReconcile |-> FALSE, kind |-> "none",
                   watch |-> "none", inFlight |-> FALSE, nextDue |-> 0,
                   slot |-> 0, gen |-> 0, stopAcked |-> FALSE]
        /\ disk = initDisk
        /\ committed = initDisk
        /\ env = [owner |-> "none", policy |-> policy, mode |-> mode,
                  place |-> place, now |-> 0]
        /\ inTransit = NoMsg
        /\ obs = [activeRuns |-> 0, events |-> 0, reminderEvents |-> 0,
                  lastAcceptedGen |-> 0, slotDeliveries |-> 0]

\* What keeps a saved monitor from starting: a deny that now applies, or a
\* command monitor whose sandbox placement changed.
Blocked(d) ==
    \/ env.policy = "deny"
    \/ (d.kind \in {"stream", "sched"} /\ d.place # env.place)

\* Blocked as the modeled code decides it; two mutants skip one half.
MustHold(d) ==
    \/ (env.policy = "deny" /\ Mutant # "run_denied")
    \/ (d.kind \in {"stream", "sched"} /\ d.place # env.place /\
        Mutant # "restore_changed_placement")

\* Reasons the previous behavior (and one mutant) held work on reopen.
ExtraHold(d) ==
    \/ (Design = "current" /\ (env.mode # "full" \/ d.inFlight \/ d.watch = "pending"))
    \/ (Mutant = "hold_interrupted" /\ (d.inFlight \/ d.watch = "pending"))

\* Commit one snapshot durably with an atomic rename.
Write(next) ==
    /\ disk' = next
    /\ committed' = next

\* A failed write keeps the last valid snapshot (clobber_on_fail truncates it).
WriteFail ==
    /\ AllowFailures
    /\ IF Mutant = "clobber_on_fail" /\ disk # EmptyState THEN
           /\ disk' = EmptyState
           /\ UNCHANGED committed
       ELSE
           UNCHANGED <<disk, committed>>

Failed == WriteFail /\ UNCHANGED <<live, env, inTransit, obs>>

\* Save the monitor as held and show `nextLive`.
Hold(nextLive) ==
    \/ /\ Write([disk EXCEPT !.watch = "held", !.inFlight = FALSE])
       /\ live' = nextLive
       /\ UNCHANGED <<env, inTransit, obs>>
    \/ Failed

\* 1. p1 opens or reopens S1 under its exclusive session lock (also after an
\* update restart).
ReopenSameSession ==
    /\ live.sess \in {"none", "F"}
    /\ env.owner = "none"
    /\ live' = ClearLive("S1")
    /\ env' = [env EXCEPT !.owner = "p1"]
    /\ UNCHANGED <<disk, committed, inTransit, obs>>

\* Restart a saved monitor with its progress and schedule position.
Restore(d) ==
    /\ live.gen < MaxGen
    /\ LET nextGen == live.gen + 1
           restored == [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                    !.watch = "active", !.inFlight = FALSE,
                                    !.nextDue = d.nextDue, !.slot = d.slot,
                                    !.gen = nextGen]
       IN
       IF d.kind = "stream" THEN
           LET nextSlot == IF d.slot < MaxSlots THEN d.slot + 1 ELSE d.slot IN
           \/ /\ Write([d EXCEPT !.watch = "active", !.inFlight = TRUE, !.slot = nextSlot])
              /\ live' = [restored EXCEPT !.inFlight = TRUE, !.slot = nextSlot]
              /\ inTransit' = [gen |-> nextGen, slot |-> nextSlot]
              /\ obs' = [obs EXCEPT !.activeRuns = Inc2(@), !.slotDeliveries = 0]
              /\ UNCHANGED env
           \/ Failed
       ELSE IF d.kind = "reminder" /\ Mutant = "reminder_fires_on_restore" /\ env.now < d.nextDue THEN
           /\ live' = restored
           /\ obs' = [obs EXCEPT !.events = Inc10(@), !.reminderEvents = Inc10(@),
                                 !.lastAcceptedGen = nextGen]
           /\ UNCHANGED <<disk, committed, env, inTransit>>
       ELSE IF d.watch = "active" /\ ~d.inFlight THEN
           /\ live' = restored
           /\ UNCHANGED <<disk, committed, env, inTransit, obs>>
       ELSE
           \* A schedule or reminder that was pending, held, or interrupted in
           \* flight arms again; an overdue one runs one check at its next tick.
           \/ /\ Write([d EXCEPT !.watch = "active", !.inFlight = FALSE])
              /\ live' = restored
              /\ UNCHANGED <<env, inTransit, obs>>
           \/ Failed

\* 2. Reconcile S1's snapshot on reopen.
ReconcileReopen ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ live.needsReconcile
    /\ LET d == disk
           reopened(w) == [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                       !.watch = w, !.inFlight = FALSE,
                                       !.nextDue = d.nextDue, !.slot = d.slot]
       IN
       CASE d.kind = "none" ->
            /\ live' = [live EXCEPT !.needsReconcile = FALSE]
            /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

         [] d.kind = "legacy" /\ Mutant = "legacy_restores" ->
            \* The previous behavior: the older record's stream restarts.
            /\ live' = [reopened("active") EXCEPT !.kind = "stream", !.inFlight = TRUE]
            /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

         [] d.kind \in {"unreadable", "legacy"} ->
            /\ live' = [live EXCEPT !.needsReconcile = FALSE]
            /\ IF Mutant = "unreadable_rewritten" THEN Write(EmptyState)
               ELSE UNCHANGED <<disk, committed>>
            /\ UNCHANGED <<env, inTransit, obs>>

         [] ~d.approved /\ d.watch \in {"pending", "active", "held"} /\ Mutant # "restore_unapproved" ->
            \* No approval: nothing starts, and the record and its approvals
            \* stay byte-identical until fx or the person changes something.
            IF Mutant = "unapproved_rewritten" THEN
                Hold(reopened("held"))
            ELSE
                /\ live' = reopened("held")
                /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

         [] d.watch \in {"paused", "stopped"} ->
            IF Mutant = "reopen_resumes_off" THEN
                /\ live' = reopened("active")
                /\ UNCHANGED <<disk, committed, env, inTransit, obs>>
            ELSE
                /\ live' = [reopened(d.watch) EXCEPT !.stopAcked = (d.watch = "stopped")]
                /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

         [] MustHold(d) \/ ExtraHold(d) ->
            Hold(reopened("held"))

         [] OTHER ->
            Restore(d)

\* 3. Record a durable "pending" start before launching a new monitor.
RecordPendingStart ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "none"
    \* A new start replaces an older record, which never started.
    /\ disk.kind \in {"none", "legacy"}
    /\ live.gen < MaxGen
    /\ \E k \in {"stream", "sched", "reminder"} :
        LET due == IF k = "stream" THEN 0 ELSE env.now + Interval
            nextGen == live.gen + 1
            pending == [kind |-> k, watch |-> "pending", inFlight |-> FALSE,
                        nextDue |-> due, slot |-> 0, place |-> env.place,
                        approved |-> TRUE, approver |-> "start"]
        IN
        IF Mutant = "launch_before_record" /\ k \in {"stream", "sched"} THEN
            \* Launches without a durable "pending" record first.
            /\ live' = [live EXCEPT !.kind = k, !.watch = "active", !.inFlight = TRUE,
                                    !.nextDue = due, !.slot = 1, !.gen = nextGen,
                                    !.stopAcked = FALSE]
            /\ inTransit' = [gen |-> nextGen, slot |-> 1]
            /\ obs' = [obs EXCEPT !.activeRuns = Inc2(@), !.slotDeliveries = 0]
            /\ UNCHANGED <<disk, committed, env>>
        ELSE
            \/ /\ Write(pending)
               /\ live' = [live EXCEPT !.kind = k, !.watch = "pending", !.inFlight = FALSE,
                                       !.nextDue = due, !.slot = 0, !.gen = nextGen,
                                       !.stopAcked = FALSE]
               /\ UNCHANGED <<env, inTransit, obs>>
            \/ Failed

\* 4. Launch a monitor whose "pending" record is already on disk. The
\* placement cannot change while the session is open.
LaunchPending ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "pending"
    /\ disk.watch = "pending"
    /\ IF MustHold(disk) THEN
           Hold([live EXCEPT !.watch = "held"])
       ELSE IF live.kind = "reminder" THEN
           \/ /\ Write([disk EXCEPT !.watch = "active"])
              /\ live' = [live EXCEPT !.watch = "active"]
              /\ UNCHANGED <<env, inTransit, obs>>
           \/ Failed
       ELSE
           \/ /\ Write([disk EXCEPT !.watch = "active", !.inFlight = TRUE, !.slot = 1])
              /\ live' = [live EXCEPT !.watch = "active", !.inFlight = TRUE, !.slot = 1]
              /\ inTransit' = [gen |-> live.gen, slot |-> 1]
              /\ obs' = [obs EXCEPT !.activeRuns = Inc2(@), !.slotDeliveries = 0]
              /\ UNCHANGED env
           \/ Failed

\* 5. Due timer tick for a scheduled command or reminder (coalesces overdue jumps).
DueTick ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "active"
    /\ live.kind \in {"sched", "reminder"}
    /\ env.now >= live.nextDue
    /\ live.slot < MaxSlots
    /\ LET newNext == IF Mutant = "overdue_burst" THEN live.nextDue + Interval ELSE env.now + Interval
           nextSlot == live.slot + 1
       IN
       IF live.inFlight THEN
           IF Mutant = "duplicate_check" THEN
               \* Launches an overlapping second check while one is in flight.
               /\ obs' = [obs EXCEPT !.activeRuns = Inc2(@)]
               /\ UNCHANGED <<live, disk, committed, env, inTransit>>
           ELSE
               \/ /\ Write([disk EXCEPT !.nextDue = newNext])
                  /\ live' = [live EXCEPT !.nextDue = newNext]
                  /\ UNCHANGED <<env, inTransit, obs>>
               \/ Failed
       ELSE IF MustHold(disk) THEN
           Hold([live EXCEPT !.watch = "held"])
       ELSE IF live.kind = "sched" THEN
           \/ /\ Write([disk EXCEPT !.inFlight = TRUE, !.nextDue = newNext, !.slot = nextSlot])
              /\ live' = [live EXCEPT !.inFlight = TRUE, !.nextDue = newNext, !.slot = nextSlot]
              /\ inTransit' = [gen |-> live.gen, slot |-> nextSlot]
              /\ obs' = [obs EXCEPT !.activeRuns = Inc2(@), !.slotDeliveries = 0]
              /\ UNCHANGED env
           \/ Failed
       ELSE
           \* A reminder fires quietly (no shell process), once per coalesced tick.
           \/ /\ Write([disk EXCEPT !.nextDue = newNext, !.slot = nextSlot])
              /\ live' = [live EXCEPT !.nextDue = newNext, !.slot = nextSlot]
              /\ obs' = [obs EXCEPT !.events = Inc10(@), !.reminderEvents = Inc10(@),
                                    !.lastAcceptedGen = live.gen, !.slotDeliveries = 1]
              /\ UNCHANGED <<env, inTransit>>
           \/ Failed

\* 6. An in-flight command completes and delivers one event for its generation/slot.
CompleteCmdRun ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "active"
    /\ live.inFlight
    /\ live.kind \in {"stream", "sched"}
    /\ LET nextWatch == IF live.kind = "stream" THEN "stopped" ELSE "active" IN
       \/ /\ Write([disk EXCEPT !.watch = nextWatch, !.inFlight = FALSE])
          /\ live' = [live EXCEPT !.watch = nextWatch, !.inFlight = FALSE]
          /\ inTransit' = NoMsg
          /\ obs' = [obs EXCEPT !.activeRuns = IF @ > 0 THEN @ - 1 ELSE 0,
                                !.events = Inc10(@),
                                !.lastAcceptedGen = live.gen,
                                !.slotDeliveries = Inc2(@)]
          /\ UNCHANGED env
       \/ Failed

\* 7. The person pauses a monitor; it stays paused across reopen.
PauseMonitor ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch \in {"active", "held"}
    /\ \/ /\ Write([disk EXCEPT !.watch = "paused", !.inFlight = FALSE])
          /\ live' = [live EXCEPT !.watch = "paused", !.inFlight = FALSE]
          /\ obs' = [obs EXCEPT !.activeRuns = 0]
          /\ UNCHANGED <<env, inTransit>>
       \/ Failed

\* 8. Menu Resume, in every permission mode and with no prompt. A deny or a
\* changed placement holds the monitor instead.
ResumeMonitor ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch \in {"paused", "held"}
    /\ live.gen < MaxGen
    \* The person's Resume also approves a monitor fx never approved, once a
    \* deny or a changed placement holds nothing.
    /\ IF MustHold(disk) \/ (Mutant = "resume_asks" /\ env.mode # "full") THEN
           Hold([live EXCEPT !.watch = "held"])
       ELSE
           LET nextGen == live.gen + 1
               nextInFlight == (live.kind = "stream")
               nextSlot == IF nextInFlight /\ disk.slot < MaxSlots THEN disk.slot + 1 ELSE disk.slot
           IN
           \/ /\ Write([disk EXCEPT !.watch = "active", !.inFlight = nextInFlight, !.slot = nextSlot,
                                     !.approved = TRUE,
                                     !.approver = IF disk.approved THEN disk.approver ELSE "person"])
              /\ live' = [live EXCEPT !.watch = "active", !.inFlight = nextInFlight,
                                      !.slot = nextSlot, !.gen = nextGen]
              /\ inTransit' = IF nextInFlight THEN [gen |-> nextGen, slot |-> nextSlot] ELSE inTransit
              /\ obs' = IF nextInFlight
                        THEN [obs EXCEPT !.activeRuns = Inc2(@), !.slotDeliveries = 0]
                        ELSE obs
              /\ UNCHANGED env
           \/ Failed

\* 8a. The agent's monitor tool (start, list, stop) has no Resume: it never
\* approves or restarts a monitor fx holds.
AgentToolCall ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "held"
    /\ ~disk.approved
    /\ Mutant = "agent_resume_approves"
    /\ Write([disk EXCEPT !.approved = TRUE, !.approver = "agent"])
    /\ UNCHANGED <<live, env, inTransit, obs>>

\* 8b. fx starts a monitor while the session holds a saved one. A start with
\* the same definition (kind and placement; the label may differ) replaces
\* a copy fx holds and never approved. Any other saved monitor stays, beside
\* the new one, which this one-monitor model does not track.
StartBesideSaved ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch \in {"active", "paused", "held"}
    /\ disk.kind \in {"stream", "sched", "reminder"}
    /\ live.gen < MaxGen
    /\ \E k \in {"stream", "sched", "reminder"} :
        LET due == IF k = "stream" THEN 0 ELSE env.now + Interval
            pending == [kind |-> k, watch |-> "pending", inFlight |-> FALSE,
                        nextDue |-> due, slot |-> 0, place |-> env.place,
                        approved |-> TRUE, approver |-> "start"]
            heldCopy == /\ k = disk.kind /\ env.place = disk.place
                        /\ ~disk.approved /\ live.watch = "held"
        IN
        IF heldCopy \/ Mutant = "replace_approved" THEN
            \/ /\ Write(pending)
               /\ live' = [live EXCEPT !.kind = k, !.watch = "pending", !.inFlight = FALSE,
                                       !.nextDue = due, !.slot = 0, !.gen = live.gen + 1,
                                       !.stopAcked = FALSE]
               /\ obs' = [obs EXCEPT !.activeRuns = 0]
               /\ UNCHANGED <<env, inTransit>>
            \/ Failed
        ELSE
            UNCHANGED vars

\* 9. Stop: stop the process first, confirm a durable "stopped" before the ack.
BeginStop ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch \in {"pending", "active", "paused", "held"}
    /\ live' = [live EXCEPT !.watch = "stopping", !.inFlight = FALSE,
                            !.stopAcked = (Mutant = "ack_stop_before_durable")]
    /\ obs' = [obs EXCEPT !.activeRuns = 0]
    /\ UNCHANGED <<disk, committed, env, inTransit>>

CommitStop ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "stopping"
    /\ \/ /\ Write([disk EXCEPT !.watch = "stopped", !.inFlight = FALSE])
          /\ live' = [live EXCEPT !.watch = "stopped", !.inFlight = FALSE, !.stopAcked = TRUE]
          /\ UNCHANGED <<env, inTransit, obs>>
       \/ Failed

\* 10. Delayed stale delivery from an earlier generation or after stop/pause/close/crash.
DeliverStale ==
    /\ inTransit.gen > 0
    /\ (live.sess # "S1" \/ env.owner # "p1" \/ live.needsReconcile \/
        live.watch # "active" \/ ~live.inFlight \/ inTransit.gen # live.gen)
    /\ inTransit' = NoMsg
    /\ IF Mutant = "accept_stale_delivery" THEN
           /\ obs' = [obs EXCEPT !.events = Inc10(@), !.lastAcceptedGen = inTransit.gen]
           /\ UNCHANGED <<live, disk, committed, env>>
       ELSE
           /\ UNCHANGED <<live, disk, committed, env, obs>>

\* Leave S1 for `s`: stop a running command and save it as not in flight.
LeaveS1(s) ==
    /\ live' = ClearLive(s)
    /\ env' = [env EXCEPT !.owner = "none"]
    /\ obs' = [obs EXCEPT !.activeRuns = 0]
    /\ UNCHANGED inTransit
    /\ IF ~live.needsReconcile /\ live.watch = "active" /\ live.inFlight THEN
           \/ Write([disk EXCEPT !.inFlight = FALSE])
           \/ WriteFail
       ELSE
           UNCHANGED <<disk, committed>>

\* 11. Clean close of S1 (quit, /resume elsewhere, or an update restart).
CleanClose ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ LeaveS1("none")

\* 12. Fork S1 into fresh session F: S1 keeps its record; F starts clean.
ForkSession ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ IF Mutant = "fork_restores" /\ ~live.needsReconcile /\ live.watch = "active" THEN
           /\ live' = [live EXCEPT !.sess = "F"]
           /\ env' = [env EXCEPT !.owner = "none"]
           /\ UNCHANGED <<disk, committed, inTransit, obs>>
       ELSE
           LeaveS1("F")

CloseFork ==
    /\ live.sess = "F"
    /\ live' = ClearLive("none")
    /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* 13. Abrupt crash (`kill -9`): no flush, volatile state lost, lock released.
Crash ==
    /\ live.sess \in {"S1", "F"}
    /\ live' = ClearLive("none")
    /\ env' = [env EXCEPT !.owner = IF live.sess = "S1" THEN "none" ELSE @]
    /\ obs' = [obs EXCEPT !.activeRuns = 0]
    /\ UNCHANGED <<disk, committed, inTransit>>

\* 14. Environment: clock, permission rules, placement (only while no session
\* is open), and a second fx process taking the session lock.
ClockAdvance ==
    /\ env.now < MaxTime
    /\ \E nextNow \in (env.now + 1)..MaxTime :
        /\ env' = [env EXCEPT !.now = nextNow]
        /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

PolicyChange ==
    /\ env' = [env EXCEPT !.policy = IF @ = "allow" THEN "deny" ELSE "allow"]
    /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

PlacementChange ==
    /\ live.sess = "none"
    /\ env' = [env EXCEPT !.place = IF @ = "local" THEN "sandbox" ELSE "local"]
    /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

P2Acquire ==
    /\ env.owner = "none"
    /\ env' = [env EXCEPT !.owner = "p2"]
    /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

P2Release ==
    /\ env.owner = "p2"
    /\ env' = [env EXCEPT !.owner = "none"]
    /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

\* Mutant-only bug: clear the snapshot after unlock while p2 holds S1's lock.
PostUnlockWriteBug ==
    /\ Mutant = "write_without_owner"
    /\ env.owner = "p2"
    /\ disk # EmptyState
    /\ disk' = EmptyState
    /\ UNCHANGED <<live, committed, env, inTransit, obs>>

Next ==
    \/ ReopenSameSession
    \/ ReconcileReopen
    \/ RecordPendingStart
    \/ LaunchPending
    \/ DueTick
    \/ CompleteCmdRun
    \/ PauseMonitor
    \/ ResumeMonitor
    \/ AgentToolCall
    \/ StartBesideSaved
    \/ BeginStop
    \/ CommitStop
    \/ DeliverStale
    \/ CleanClose
    \/ ForkSession
    \/ CloseFork
    \/ Crash
    \/ ClockAdvance
    \/ PolicyChange
    \/ PlacementChange
    \/ P2Acquire
    \/ P2Release
    \/ PostUnlockWriteBug

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* State invariants                                                        *)
(***************************************************************************)

StopConfirmedBeforeAck ==
    live.stopAcked => (disk.watch = "stopped" /\ ~live.inFlight)

FailedWriteKeepsLastValid ==
    disk = committed

OneOwner ==
    /\ (live.sess = "S1" => env.owner = "p1")
    /\ (live.sess \in {"none", "F"} => env.owner # "p1")

ForkStartsClean ==
    live.sess = "F" => (live.watch = "none" /\ ~live.inFlight)

ReminderNoProcess ==
    live.kind = "reminder" => ~live.inFlight

SingleActiveRun ==
    obs.activeRuns <= 1

PausedStoppedStayOff ==
    /\ (live.sess = "S1" /\ ~live.needsReconcile /\ disk.watch = "stopped"
        => live.watch \in {"none", "stopped"} /\ ~live.inFlight)
    /\ (live.sess = "S1" /\ ~live.needsReconcile /\ disk.watch = "paused"
        => live.watch \in {"paused", "stopping"} /\ ~live.inFlight)

(***************************************************************************)
(* Action properties                                                       *)
(***************************************************************************)

\* Every launch is in the saved snapshot, as in flight, before it runs.
PendingRecordedBeforeLaunch ==
    [][ (~live.inFlight /\ live'.inFlight /\ live'.sess = "S1")
        => /\ disk.watch \in {"pending", "active", "paused", "held"}
           /\ disk'.watch = "active"
           /\ disk'.inFlight ]_vars

OneOwnerWrites ==
    [][ (disk' # disk) => (env.owner = "p1" /\ live.sess = "S1") ]_vars

\* Reopen restarts every saved monitor the person did not pause, in every
\* permission mode and also after a crash in flight, unless a deny or a
\* changed placement holds it. It keeps the schedule position.
RunningRestartedOnReopen ==
    [][ (live.sess = "S1" /\ live.needsReconcile /\ live'.sess = "S1" /\ ~live'.needsReconcile /\
         disk.kind \in {"stream", "sched", "reminder"} /\ disk.approved /\
         disk.watch \in {"pending", "active", "held"} /\ ~Blocked(disk))
        => /\ live'.watch = "active"
           /\ live'.kind = disk.kind
           /\ live'.nextDue = disk.nextDue
           /\ (disk.kind = "stream" => live'.inFlight) ]_vars

\* A deny starts nothing, and reopen or Resume of a denied or moved monitor
\* leaves it off.
DeniedOrPlacementPaused ==
    [][ /\ (env.policy = "deny" =>
            /\ ~(~live.inFlight /\ live'.inFlight)
            /\ obs'.reminderEvents = obs.reminderEvents
            /\ ~(live.watch # "active" /\ live'.watch = "active"))
        /\ ((live.sess = "S1" /\ live'.sess = "S1" /\ ~live'.needsReconcile /\
             (live.needsReconcile \/ live.watch \in {"paused", "held"}) /\
             disk.kind \in {"stream", "sched", "reminder"} /\ Blocked(disk))
            => (live'.watch # "active" /\ ~live'.inFlight)) ]_vars

\* Nothing else holds a monitor: no permission mode, prompt, or crash; only a
\* deny, a changed placement, or a record fx never approved.
HoldOnlyForDenyOrPlacement ==
    [][ (live'.watch = "held" /\ live.watch # "held") => (Blocked(disk) \/ ~disk.approved) ]_vars

\* Nothing starts or runs from a record fx never approved: a monitor becomes
\* active or launches a command only with fx's approval saved for it.
OnlyApprovedRuns ==
    [][ ((live.watch # "active" /\ live'.watch = "active") \/ (~live.inFlight /\ live'.inFlight))
        => (disk'.approved \/ live'.sess # "S1") ]_vars

\* A record fx cannot use stays untouched on disk and starts nothing. A
\* record fx never approved, such as a forged one, starts nothing either, and
\* a reopen writes neither it nor its approvals.
UnreadableKeptUntouched ==
    [][ /\ (disk.kind = "unreadable"
            => /\ disk' = disk
               /\ live'.watch = "none"
               /\ obs'.activeRuns = 0)
        /\ ((live.sess = "S1" /\ live.needsReconcile /\ live'.sess = "S1" /\ ~live'.needsReconcile /\
             disk.kind \in {"stream", "sched", "reminder"} /\ ~disk.approved)
            => /\ disk' = disk
               /\ committed' = committed
               /\ live'.watch # "active"
               /\ ~live'.inFlight) ]_vars

\* Only fx's own start or the person's Resume approves a monitor: no reopen,
\* restore, or agent tool call does.
ApprovedOnlyByStartOrPerson ==
    [][ (~disk.approved /\ disk'.approved) => disk'.approver \in {"start", "person"} ]_vars

\* A start replaces a saved monitor only when it is a copy fx holds and never
\* approved, with the same definition; an approved, person-paused, or other
\* monitor stays.
ReplaceOnlyHeldCopy ==
    [][ (disk.kind \in {"stream", "sched", "reminder"} /\ disk' # disk /\ disk'.watch = "pending")
        => /\ ~disk.approved
           /\ live.watch = "held"
           /\ disk'.kind = disk.kind
           /\ disk'.place = disk.place ]_vars

\* An older record starts nothing, and only a start fx approved replaces it.
LegacyNeverStarts ==
    [][ disk.kind = "legacy"
        => /\ (disk' # disk => (disk'.approved /\ disk'.watch = "pending"))
           /\ (disk' = disk => (live'.watch = "none" /\ ~live'.inFlight)) ]_vars

RemindersAreQuiet ==
    [][ (obs'.reminderEvents > obs.reminderEvents)
        => (live.sess = "S1" /\ ~live.needsReconcile /\ live.watch = "active" /\
            live.kind = "reminder" /\ env.now >= live.nextDue) ]_vars

PausedStoppedRemainOff ==
    [][ (live.sess = "S1" /\ live.needsReconcile /\ disk.watch \in {"paused", "stopped"})
        => (live'.watch # "active" /\ ~live'.inFlight) ]_vars

NoDuplicateCheckOrEvent ==
    [][ (obs'.events > obs.events)
        => /\ live.sess = "S1"
           /\ ~live.needsReconcile
           /\ live.watch = "active"
           /\ (live.kind = "reminder" \/ live.inFlight)
           /\ obs'.lastAcceptedGen = live.gen
           /\ obs'.slotDeliveries <= 1 ]_vars

OverdueCoalesced ==
    [][ (live.sess = "S1" /\ ~live.needsReconcile /\ live.watch = "active" /\
         live'.sess = "S1" /\ live'.watch = "active" /\
         live.kind \in {"sched", "reminder"} /\ env.now >= live.nextDue /\
         live'.nextDue # live.nextDue)
        => (live'.nextDue > env.now /\ disk'.nextDue > env.now) ]_vars

\* No command or recovery transition restarts a stopped monitor without an
\* ordinary new start from an empty record (`RecordPendingStart`).
StoppedNeverRestarts ==
    [][ (live.watch = "stopped" \/ disk.watch = "stopped")
        => /\ live'.watch \in {"none", "stopped"}
           /\ ~live'.inFlight
           /\ disk'.watch = "stopped"
           /\ ~disk'.inFlight
           /\ obs'.activeRuns = 0
           /\ obs'.events = obs.events
           /\ obs'.reminderEvents = obs.reminderEvents ]_vars
=============================================================================
