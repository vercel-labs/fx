------------------------- MODULE MonitorRecovery -------------------------
(***************************************************************************)
(* Formal model of monitor state recovery and automatic upgrade relaunch   *)
(* across interleaved close, crash, reopen, duplicate ticks, cancellation, *)
(* delayed stale delivery, save failure, policy change, and /fork          *)
(* (R3.3, R3.4, R3.5, R3.6, R3.7, R4.1, R4.4).                             *)
(*                                                                         *)
(* Policy "ask" is ask mode with no rule for the monitor: a start the      *)
(* person approved keeps running, a reopen keeps it paused, and a menu     *)
(* Resume asks the person the start's question                            *)
(* (src/core/app/app_monitor_actions.zig `askToResume`). Only a Yes to a   *)
(* question asked about the same pause resumes it                          *)
(* (`ResumeOnlyWithAuthority`).                                            *)
(*                                                                         *)
(* Policy "auto" is auto mode with no rule for the monitor: a reopen keeps *)
(* it paused and starts one safety review of the saved definition, and a  *)
(* menu Resume starts one too (src/core/app/app_monitor_review_job.zig).   *)
(* Only a "clear" for the same pause resumes it; a caution or an          *)
(* unavailable review keeps it paused, and the person may then be asked.  *)
(*                                                                         *)
(* Design A models the snapshot in src/core/monitor/saved.zig. The legacy  *)
(* path in src/core/app/app_monitor_runtime.zig still posts a restart note *)
(* for older records. Design = "current" models the previous behavior of  *)
(* posting that note for all records.                                      *)
(*                                                                         *)
(* The model checks two designs against the same requirements:             *)
(*   - Design A (`Design = "A"`): atomic bounded snapshot per session for  *)
(*     each meaningful transition.                                         *)
(*   - Design B (`Design = "B"`): bounded sequence journal with committed  *)
(*     transitions and atomic compaction.                                  *)
(*                                                                         *)
(* All invariants and action properties are checked directly over          *)
(* observable state, counts, generations, and pre/post transitions.        *)
(* Mutants alter transitions or disable guards without error flags.        *)
(***************************************************************************)

EXTENDS Naturals, Sequences

CONSTANTS
    Design,         \* "current", "A", or "B"
    Mutant,         \* "none" or a planted guard/transition defect
    AllowFailures,  \* BOOLEAN: FALSE for ideal simulation, TRUE otherwise
    MaxTime,        \* clock bound (e.g. 4 or 6)
    MaxGen,         \* generation bound for stale-delivery tracking (e.g. 3 or 4)
    MaxJournal,     \* journal length bound for Design B (e.g. 2 or 3)
    MaxRestarts     \* bound on auto-upgrade relaunches (e.g. 2 or 3)

Designs == {"current", "A", "B"}

Mutants == {
    "none",
    "launch_before_record",
    "ack_stop_before_durable",
    "a_clobber_on_fail",
    "b_compact_drops_journal",
    "b_journal_overflow",
    "restart_unknown_inflight",
    "write_without_owner",
    "fork_restores",
    "run_denied_or_uncertain",
    "legacy_auto_restore",
    "reminder_fires_on_restore",
    "reopen_resumes_off",
    "accept_stale_delivery",
    "duplicate_check",
    "overdue_burst",
    "upgrade_during_busy",
    "upgrade_during_inflight",
    "upgrade_unsafe_stream",
    "approve_stale_resume",
    "resume_on_caution"
}

ASSUME /\ Design \in Designs
       /\ Mutant \in Mutants
       /\ AllowFailures \in BOOLEAN
       /\ MaxTime \in 4..8
       /\ MaxGen \in 2..5
       /\ MaxJournal \in 1..4
       /\ MaxRestarts \in 1..4

Interval == 2
MaxSlots == 6

Sessions == {"none", "S1", "F"}
Owners == {"none", "p1", "p2"}
Policies == {"allow", "ask", "auto", "deny", "uncertain"}
Verdicts == {"none", "clear", "caution", "unavailable"}
Kinds == {"none", "stream", "sched", "reminder", "legacy"}
LiveKinds == {"none", "stream", "sched", "reminder"}
WatchStates == {"none", "pending", "active", "paused", "stopping", "stopped"}
DiskWatchStates == {"none", "pending", "active", "paused", "stopped"}
UpgradeStates == {"none", "waiting", "drained_stream"}

EmptyState ==
    [kind |-> "none", watch |-> "none", inFlight |-> FALSE, safe |-> TRUE,
     nextDue |-> 0, slot |-> 0]

LegacyState ==
    [kind |-> "legacy", watch |-> "active", inFlight |-> FALSE, safe |-> FALSE,
     nextDue |-> 0, slot |-> 0]

NoMsg == [gen |-> 0, slot |-> 0]

ApplyOp(st, e) ==
    CASE e.op = "init_pending" ->
            [kind |-> e.kind, watch |-> "pending", inFlight |-> FALSE, safe |-> e.safe,
             nextDue |-> e.due, slot |-> 0]
      [] e.op = "watch" ->
            [st EXCEPT !.watch = e.watch, !.inFlight = e.inFlight, !.slot = e.slot]
      [] e.op = "tick" ->
            [st EXCEPT !.inFlight = e.inFlight, !.nextDue = e.due, !.slot = e.slot]
      [] e.op = "retire_legacy" ->
            EmptyState

RECURSIVE FoldJournal(_, _)
FoldJournal(base, j) ==
    IF Len(j) = 0 THEN base
    ELSE FoldJournal(ApplyOp(base, Head(j)), Tail(j))

DiskView(d) ==
    IF Design = "B" THEN FoldJournal(d.base, d.journal) ELSE d.snap

VARIABLES
    live,       \* volatile p1 runtime record
    disk,       \* durable S1 storage record: [snap, base, journal]
    committed,  \* last durably committed MState for S1
    env,        \* external actors/environment: [owner, busy, policy, now]
    inTransit,  \* delayed completion/event message: [gen, slot]
    obs         \* observable execution/delivery counters

vars == <<live, disk, committed, env, inTransit, obs>>

StateSet ==
    [kind: Kinds, watch: DiskWatchStates, inFlight: BOOLEAN, safe: BOOLEAN,
     nextDue: 0..(MaxTime + Interval), slot: 0..MaxSlots]

TypeOK ==
    /\ live \in [sess: Sessions, needsReconcile: BOOLEAN, kind: LiveKinds,
                 watch: WatchStates, inFlight: BOOLEAN, safe: BOOLEAN,
                 nextDue: 0..(MaxTime + Interval), slot: 0..MaxSlots,
                 gen: 0..MaxGen, stopAcked: BOOLEAN, legacyQueued: BOOLEAN,
                 upgrade: UpgradeStates, askOpen: BOOLEAN, askGen: 0..MaxGen,
                 reviewOpen: BOOLEAN, reviewGen: 0..MaxGen, verdict: Verdicts]
    /\ disk.snap \in StateSet
    /\ disk.base \in StateSet
    /\ committed \in StateSet
    /\ env \in [owner: Owners, busy: BOOLEAN, policy: Policies, now: 0..MaxTime]
    /\ inTransit \in [gen: 0..MaxGen, slot: 0..MaxSlots]
    /\ obs \in [activeRuns: 0..2, events: 0..10, reminderEvents: 0..10,
                legacyDelivered: 0..2, restarts: 0..MaxRestarts,
                lastAcceptedGen: 0..MaxGen, slotDeliveries: 0..2]

ClearLive(s) ==
    [live EXCEPT !.sess = s, !.needsReconcile = (s = "S1"), !.kind = "none",
                 !.watch = "none", !.inFlight = FALSE, !.safe = TRUE,
                 !.nextDue = 0, !.slot = 0, !.stopAcked = FALSE,
                 !.legacyQueued = FALSE, !.upgrade = "none",
                 !.askOpen = FALSE, !.askGen = 0,
                 !.reviewOpen = FALSE, !.reviewGen = 0, !.verdict = "none"]

Init ==
    \E initDisk \in {EmptyState, LegacyState}, initPolicy \in Policies :
        /\ live = [sess |-> "none", needsReconcile |-> FALSE, kind |-> "none",
                   watch |-> "none", inFlight |-> FALSE, safe |-> TRUE,
                   nextDue |-> 0, slot |-> 0, gen |-> 0,
                   stopAcked |-> FALSE, legacyQueued |-> FALSE, upgrade |-> "none",
                   askOpen |-> FALSE, askGen |-> 0,
                   reviewOpen |-> FALSE, reviewGen |-> 0, verdict |-> "none"]
        /\ disk = [snap |-> initDisk, base |-> initDisk, journal |-> <<>>]
        /\ committed = initDisk
        /\ env = [owner |-> "none", busy |-> FALSE, policy |-> initPolicy, now |-> 0]
        /\ inTransit = NoMsg
        /\ obs = [activeRuns |-> 0, events |-> 0, reminderEvents |-> 0,
                  legacyDelivered |-> 0, restarts |-> 0, lastAcceptedGen |-> 0,
                  slotDeliveries |-> 0]

\* Commit one transition durably to S1's storage.
WriteSuccess(op, nextState) ==
    IF Design = "B" THEN
        IF Len(disk.journal) < MaxJournal \/ (Mutant = "b_journal_overflow" /\ Len(disk.journal) <= MaxJournal) THEN
            /\ disk' = [disk EXCEPT !.journal = Append(@, op)]
            /\ committed' = nextState
        ELSE
            /\ disk' = [disk EXCEPT !.base = nextState, !.journal = <<>>]
            /\ committed' = nextState
    ELSE
        /\ disk' = [disk EXCEPT !.snap = nextState]
        /\ committed' = nextState

\* Failed write preserves last valid state (except a_clobber_on_fail truncating snap).
WriteFail ==
    /\ AllowFailures
    /\ IF Design = "A" /\ Mutant = "a_clobber_on_fail" /\ disk.snap # EmptyState THEN
           /\ disk' = [disk EXCEPT !.snap = EmptyState]
           /\ UNCHANGED committed
       ELSE
           /\ UNCHANGED <<disk, committed>>

\* 1. p1 opens or reopens S1 under exclusive session lock.
ReopenSameSession ==
    /\ live.sess \in {"none", "F"}
    /\ env.owner = "none"
    /\ live' = ClearLive("S1")
    /\ env' = [env EXCEPT !.owner = "p1", !.busy = FALSE]
    /\ UNCHANGED <<disk, committed, inTransit, obs>>

\* 2. Reconcile S1's durable state upon reopen (also used after auto-upgrade relaunch).
ReconcileReopen ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ live.needsReconcile
    /\ LET d == DiskView(disk) IN
       CASE d.kind = "none" ->
            /\ live' = [live EXCEPT !.needsReconcile = FALSE]
            /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

         [] d.kind = "legacy" ->
            IF Mutant = "legacy_auto_restore" THEN
                /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = "stream",
                                        !.watch = "active", !.inFlight = TRUE,
                                        !.safe = FALSE]
                /\ obs' = [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2]
                /\ UNCHANGED <<disk, committed, env, inTransit>>
            ELSE
                /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.legacyQueued = TRUE]
                /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

         [] d.watch \in {"paused", "stopped"} ->
            IF Mutant = "reopen_resumes_off" THEN
                /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                        !.watch = "active", !.inFlight = FALSE,
                                        !.safe = d.safe, !.nextDue = d.nextDue,
                                        !.slot = d.slot]
                /\ UNCHANGED <<disk, committed, env, inTransit, obs>>
            ELSE
                /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                        !.watch = d.watch, !.inFlight = FALSE,
                                        !.safe = d.safe, !.nextDue = d.nextDue,
                                        !.slot = d.slot,
                                        !.stopAcked = (d.watch = "stopped")]
                /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

         [] (d.watch = "pending" \/ d.inFlight) ->
            IF Mutant = "restart_unknown_inflight" THEN
                /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                        !.watch = "active", !.inFlight = TRUE,
                                        !.safe = d.safe, !.nextDue = d.nextDue,
                                        !.slot = d.slot]
                /\ obs' = [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2]
                /\ UNCHANGED <<disk, committed, env, inTransit>>
            ELSE
                LET op == [op |-> "watch", watch |-> "paused", inFlight |-> FALSE, slot |-> d.slot]
                    nextState == [d EXCEPT !.watch = "paused", !.inFlight = FALSE]
                IN
                \/ /\ WriteSuccess(op, nextState)
                   /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                           !.watch = "paused", !.inFlight = FALSE,
                                           !.safe = d.safe, !.nextDue = d.nextDue,
                                           !.slot = d.slot]
                   /\ UNCHANGED <<env, inTransit, obs>>
                \/ /\ WriteFail
                   /\ UNCHANGED <<live, env, inTransit, obs>>

         [] (d.watch = "active" /\ ~d.inFlight /\ (env.policy # "allow" \/ ~d.safe)) ->
            IF Mutant = "run_denied_or_uncertain" /\ env.policy \in {"deny", "uncertain"} /\ d.safe THEN
                /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                        !.watch = "active", !.inFlight = FALSE,
                                        !.safe = d.safe, !.nextDue = d.nextDue,
                                        !.slot = d.slot]
                /\ UNCHANGED <<disk, committed, env, inTransit, obs>>
            ELSE
                LET op == [op |-> "watch", watch |-> "paused", inFlight |-> FALSE, slot |-> d.slot]
                    nextState == [d EXCEPT !.watch = "paused", !.inFlight = FALSE]
                    \* Auto mode with no rule asks the safety review about this pause.
                    reviews == env.policy = "auto" /\ d.safe
                IN
                \/ /\ WriteSuccess(op, nextState)
                   /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                           !.watch = "paused", !.inFlight = FALSE,
                                           !.safe = d.safe, !.nextDue = d.nextDue,
                                           !.slot = d.slot, !.reviewOpen = reviews,
                                           !.reviewGen = IF reviews THEN live.gen ELSE 0]
                   /\ UNCHANGED <<env, inTransit, obs>>
                \/ /\ WriteFail
                   /\ UNCHANGED <<live, env, inTransit, obs>>

         [] OTHER ->
            \* Permitted safe active work (`d.watch = "active" /\ ~d.inFlight /\ d.safe /\ policy = "allow"`).
            IF Design = "current" THEN
                \* The previous implementation posted a restart note instead of restoring.
                /\ live' = [live EXCEPT !.needsReconcile = FALSE]
                /\ UNCHANGED <<disk, committed, env, inTransit, obs>>
            ELSE
                /\ live.gen < MaxGen
                /\ LET nextGen == live.gen + 1 IN
                   IF d.kind = "reminder" /\ Mutant = "reminder_fires_on_restore" /\ env.now < d.nextDue THEN
                       /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                               !.watch = "active", !.inFlight = FALSE,
                                               !.safe = TRUE, !.nextDue = d.nextDue,
                                               !.slot = d.slot, !.gen = nextGen]
                       /\ obs' = [obs EXCEPT !.events = IF @ < 10 THEN @ + 1 ELSE 10,
                                             !.reminderEvents = IF @ < 10 THEN @ + 1 ELSE 10,
                                             !.lastAcceptedGen = nextGen]
                       /\ UNCHANGED <<disk, committed, env, inTransit>>
                   ELSE IF d.kind = "stream" THEN
                       LET nextSlot == IF d.slot < MaxSlots THEN d.slot + 1 ELSE d.slot
                           op == [op |-> "watch", watch |-> "active", inFlight |-> TRUE, slot |-> nextSlot]
                           nextState == [d EXCEPT !.watch = "active", !.inFlight = TRUE, !.slot = nextSlot]
                       IN
                       \/ /\ WriteSuccess(op, nextState)
                          /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = "stream",
                                                  !.watch = "active", !.inFlight = TRUE,
                                                  !.safe = TRUE, !.nextDue = 0,
                                                  !.slot = nextSlot, !.gen = nextGen]
                          /\ inTransit' = [gen |-> nextGen, slot |-> nextSlot]
                          /\ obs' = [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2,
                                                !.slotDeliveries = 0]
                          /\ UNCHANGED env
                       \/ /\ WriteFail
                          /\ UNCHANGED <<live, env, inTransit, obs>>
                   ELSE
                       \* Safe scheduled command (idle) or reminder restores quietly.
                       /\ live' = [live EXCEPT !.needsReconcile = FALSE, !.kind = d.kind,
                                               !.watch = "active", !.inFlight = FALSE,
                                               !.safe = TRUE, !.nextDue = d.nextDue,
                                               !.slot = d.slot, !.gen = nextGen]
                       /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* 3. Deliver legacy old record to agent as data only, retiring it durably.
DeliverLegacyData ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.legacyQueued
    /\ DiskView(disk).kind = "legacy"
    /\ obs.legacyDelivered < 2
    /\ \/ /\ WriteSuccess([op |-> "retire_legacy"], EmptyState)
          /\ live' = [live EXCEPT !.legacyQueued = FALSE]
          /\ obs' = [obs EXCEPT !.legacyDelivered = @ + 1]
          /\ UNCHANGED <<env, inTransit>>
       \/ /\ WriteFail
          /\ UNCHANGED <<live, env, inTransit, obs>>

\* 4. Record durable "pending" intent before launching a new monitor.
RecordPendingStart ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ ~live.legacyQueued
    /\ live.watch = "none"
    /\ DiskView(disk).kind = "none"
    /\ live.gen < MaxGen
    /\ \E k \in {"stream", "sched", "reminder"}, isSafe \in BOOLEAN :
        /\ (k # "stream" => isSafe = TRUE)
        /\ LET due == IF k = "stream" THEN 0 ELSE env.now + Interval
               nextGen == live.gen + 1
               op == [op |-> "init_pending", kind |-> k, safe |-> isSafe, due |-> due]
               nextState == [kind |-> k, watch |-> "pending", inFlight |-> FALSE,
                             safe |-> isSafe, nextDue |-> due, slot |-> 0]
           IN
           IF Mutant = "launch_before_record" /\ k \in {"stream", "sched"} THEN
               \* Launches directly without confirming durable "pending" record first.
               /\ live' = [live EXCEPT !.kind = k, !.watch = "active", !.inFlight = TRUE,
                                       !.safe = isSafe, !.nextDue = due, !.slot = 1,
                                       !.gen = nextGen, !.stopAcked = FALSE]
               /\ inTransit' = [gen |-> nextGen, slot |-> 1]
               /\ obs' = [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2,
                                     !.slotDeliveries = 0]
               /\ UNCHANGED <<disk, committed, env>>
           ELSE
               \/ /\ WriteSuccess(op, nextState)
                  /\ live' = [live EXCEPT !.kind = k, !.watch = "pending", !.inFlight = FALSE,
                                          !.safe = isSafe, !.nextDue = due, !.slot = 0,
                                          !.gen = nextGen, !.stopAcked = FALSE]
                  /\ UNCHANGED <<env, inTransit, obs>>
               \/ /\ WriteFail
                  /\ UNCHANGED <<live, env, inTransit, obs>>

\* 5. Launch a monitor whose "pending" record is already confirmed on disk.
LaunchPending ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "pending"
    /\ DiskView(disk).watch = "pending"
    /\ LET d == DiskView(disk) IN
       IF env.policy \in {"deny", "uncertain"} THEN
           IF Mutant = "run_denied_or_uncertain" THEN
               IF live.kind = "reminder" THEN
                   /\ live' = [live EXCEPT !.watch = "active", !.inFlight = FALSE]
                   /\ UNCHANGED <<disk, committed, env, inTransit, obs>>
               ELSE
                   /\ live' = [live EXCEPT !.watch = "active", !.inFlight = TRUE, !.slot = 1]
                   /\ inTransit' = [gen |-> live.gen, slot |-> 1]
                   /\ obs' = [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2,
                                         !.slotDeliveries = 0]
                   /\ UNCHANGED <<disk, committed, env>>
           ELSE
               LET op == [op |-> "watch", watch |-> "paused", inFlight |-> FALSE, slot |-> 0]
                   nextState == [d EXCEPT !.watch = "paused", !.inFlight = FALSE]
               IN
               \/ /\ WriteSuccess(op, nextState)
                  /\ live' = [live EXCEPT !.watch = "paused", !.inFlight = FALSE]
                  /\ UNCHANGED <<env, inTransit, obs>>
               \/ /\ WriteFail
                  /\ UNCHANGED <<live, env, inTransit, obs>>
       ELSE IF live.kind = "reminder" THEN
           LET op == [op |-> "watch", watch |-> "active", inFlight |-> FALSE, slot |-> 0]
               nextState == [d EXCEPT !.watch = "active", !.inFlight = FALSE]
           IN
           \/ /\ WriteSuccess(op, nextState)
              /\ live' = [live EXCEPT !.watch = "active", !.inFlight = FALSE]
              /\ UNCHANGED <<env, inTransit, obs>>
           \/ /\ WriteFail
              /\ UNCHANGED <<live, env, inTransit, obs>>
       ELSE
           LET op == [op |-> "watch", watch |-> "active", inFlight |-> TRUE, slot |-> 1]
               nextState == [d EXCEPT !.watch = "active", !.inFlight = TRUE, !.slot = 1]
           IN
           \/ /\ WriteSuccess(op, nextState)
              /\ live' = [live EXCEPT !.watch = "active", !.inFlight = TRUE, !.slot = 1]
              /\ inTransit' = [gen |-> live.gen, slot |-> 1]
              /\ obs' = [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2,
                                    !.slotDeliveries = 0]
              /\ UNCHANGED env
           \/ /\ WriteFail
              /\ UNCHANGED <<live, env, inTransit, obs>>

\* 6. Due timer tick for scheduled command or reminder (coalesces overdue jumps).
DueTick ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "active"
    /\ live.kind \in {"sched", "reminder"}
    /\ env.now >= live.nextDue
    /\ live.slot < MaxSlots
    /\ LET d == DiskView(disk)
           newNext == IF Mutant = "overdue_burst" THEN live.nextDue + Interval ELSE env.now + Interval
       IN
       IF live.inFlight THEN
           IF Mutant = "duplicate_check" THEN
               \* Launches overlapping second check while command is still in flight.
               /\ obs' = [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2]
               /\ UNCHANGED <<live, disk, committed, env, inTransit>>
           ELSE
               LET op == [op |-> "tick", inFlight |-> TRUE, due |-> newNext, slot |-> d.slot]
                   nextState == [d EXCEPT !.inFlight = TRUE, !.nextDue = newNext]
               IN
               \/ /\ WriteSuccess(op, nextState)
                  /\ live' = [live EXCEPT !.nextDue = newNext]
                  /\ UNCHANGED <<env, inTransit, obs>>
               \/ /\ WriteFail
                  /\ UNCHANGED <<live, env, inTransit, obs>>
       ELSE IF env.policy \in {"deny", "uncertain"} THEN
           IF Mutant = "run_denied_or_uncertain" THEN
               IF live.kind = "sched" THEN
                   /\ live' = [live EXCEPT !.inFlight = TRUE, !.nextDue = newNext, !.slot = @ + 1]
                   /\ obs' = [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2,
                                         !.slotDeliveries = 0]
                   /\ UNCHANGED <<disk, committed, env, inTransit>>
               ELSE
                   /\ live' = [live EXCEPT !.nextDue = newNext, !.slot = @ + 1]
                   /\ obs' = [obs EXCEPT !.events = IF @ < 10 THEN @ + 1 ELSE 10,
                                         !.reminderEvents = IF @ < 10 THEN @ + 1 ELSE 10,
                                         !.lastAcceptedGen = live.gen,
                                         !.slotDeliveries = 1]
                   /\ UNCHANGED <<disk, committed, env, inTransit>>
           ELSE
               LET op == [op |-> "watch", watch |-> "paused", inFlight |-> FALSE, slot |-> d.slot]
                   nextState == [d EXCEPT !.watch = "paused", !.inFlight = FALSE]
               IN
               \/ /\ WriteSuccess(op, nextState)
                  /\ live' = [live EXCEPT !.watch = "paused", !.inFlight = FALSE]
                  /\ UNCHANGED <<env, inTransit, obs>>
               \/ /\ WriteFail
                  /\ UNCHANGED <<live, env, inTransit, obs>>
       ELSE IF live.kind = "sched" THEN
           LET nextSlot == live.slot + 1
               op == [op |-> "tick", inFlight |-> TRUE, due |-> newNext, slot |-> nextSlot]
               nextState == [d EXCEPT !.inFlight = TRUE, !.nextDue = newNext, !.slot = nextSlot]
           IN
           \/ /\ WriteSuccess(op, nextState)
              /\ live' = [live EXCEPT !.inFlight = TRUE, !.nextDue = newNext, !.slot = nextSlot]
              /\ inTransit' = [gen |-> live.gen, slot |-> nextSlot]
              /\ obs' = [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2,
                                    !.slotDeliveries = 0]
              /\ UNCHANGED env
           \/ /\ WriteFail
              /\ UNCHANGED <<live, env, inTransit, obs>>
       ELSE
           \* Reminder firing at due time: quiet (no shell process), single coalesced firing.
           LET nextSlot == live.slot + 1
               op == [op |-> "tick", inFlight |-> FALSE, due |-> newNext, slot |-> nextSlot]
               nextState == [d EXCEPT !.inFlight = FALSE, !.nextDue = newNext, !.slot = nextSlot]
           IN
           \/ /\ WriteSuccess(op, nextState)
              /\ live' = [live EXCEPT !.nextDue = newNext, !.slot = nextSlot]
              /\ obs' = [obs EXCEPT !.events = IF @ < 10 THEN @ + 1 ELSE 10,
                                    !.reminderEvents = IF @ < 10 THEN @ + 1 ELSE 10,
                                    !.lastAcceptedGen = live.gen,
                                    !.slotDeliveries = 1]
              /\ UNCHANGED <<env, inTransit>>
           \/ /\ WriteFail
              /\ UNCHANGED <<live, env, inTransit, obs>>

\* 7. An in-flight shell command completes cleanly and delivers one event for its generation/slot.
CompleteCmdRun ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "active"
    /\ live.inFlight
    /\ live.kind \in {"stream", "sched"}
    /\ LET d == DiskView(disk)
           nextWatch == IF live.kind = "stream" THEN "stopped" ELSE "active"
           op == [op |-> "watch", watch |-> nextWatch, inFlight |-> FALSE, slot |-> d.slot]
           nextState == [d EXCEPT !.watch = nextWatch, !.inFlight = FALSE]
       IN
       \/ /\ WriteSuccess(op, nextState)
          /\ live' = [live EXCEPT !.watch = nextWatch, !.inFlight = FALSE]
          /\ inTransit' = NoMsg
          /\ obs' = [obs EXCEPT !.activeRuns = IF @ > 0 THEN @ - 1 ELSE 0,
                                !.events = IF @ < 10 THEN @ + 1 ELSE 10,
                                !.lastAcceptedGen = live.gen,
                                !.slotDeliveries = IF @ < 2 THEN @ + 1 ELSE 2]
          /\ UNCHANGED env
       \/ /\ WriteFail
          /\ UNCHANGED <<live, env, inTransit, obs>>

\* 8. Automatic upgrade / relaunch flow.
RequestAutoUpgrade ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.upgrade = "none"
    /\ obs.restarts < MaxRestarts
    /\ live' = [live EXCEPT !.upgrade = "waiting"]
    /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

CancelAutoUpgrade ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ live.upgrade = "waiting"
    /\ live' = [live EXCEPT !.upgrade = "none"]
    /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* For a safe stream, confirm clean shutdown on disk before allowing relaunch.
DrainSafeStreamForUpgrade ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.upgrade = "waiting"
    /\ ~env.busy
    /\ live.watch = "active"
    /\ live.kind = "stream"
    /\ live.inFlight
    /\ (live.safe \/ Mutant = "upgrade_unsafe_stream")
    /\ LET d == DiskView(disk)
           op == [op |-> "watch", watch |-> "active", inFlight |-> FALSE, slot |-> d.slot]
           nextState == [d EXCEPT !.watch = "active", !.inFlight = FALSE]
       IN
       \/ /\ WriteSuccess(op, nextState)
          /\ live' = [live EXCEPT !.inFlight = FALSE, !.upgrade = "drained_stream"]
          /\ obs' = [obs EXCEPT !.activeRuns = 0]
          /\ UNCHANGED <<env, inTransit>>
       \/ /\ WriteFail
          /\ UNCHANGED <<live, env, inTransit, obs>>

\* Execute automatic upgrade relaunch: exits cleanly and reopens via ReopenSameSession -> ReconcileReopen.
ExecuteUpgradeRelaunch ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.upgrade \in {"waiting", "drained_stream"}
    /\ obs.restarts < MaxRestarts
    /\ (~env.busy \/ Mutant = "upgrade_during_busy")
    /\ live.watch \in {"none", "active", "paused", "stopped"}
    /\ (~live.inFlight \/ Mutant = "upgrade_during_inflight")
    /\ (live.watch = "active" /\ live.kind = "stream" =>
            ((live.safe \/ Mutant = "upgrade_unsafe_stream") /\
             (live.upgrade = "drained_stream" \/ Mutant = "upgrade_during_inflight")))
    /\ live' = ClearLive("none")
    /\ env' = [env EXCEPT !.owner = "none", !.busy = FALSE]
    /\ obs' = [obs EXCEPT !.restarts = @ + 1,
                          !.activeRuns = IF Mutant = "upgrade_during_inflight" THEN @ ELSE 0]
    /\ UNCHANGED <<disk, committed, inTransit>>

\* 10. Explicit pause and resume.
PauseMonitor ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "active"
    /\ LET d == DiskView(disk)
           op == [op |-> "watch", watch |-> "paused", inFlight |-> FALSE, slot |-> d.slot]
           nextState == [d EXCEPT !.watch = "paused", !.inFlight = FALSE]
       IN
       \/ /\ WriteSuccess(op, nextState)
          /\ live' = [live EXCEPT !.watch = "paused", !.inFlight = FALSE, !.upgrade = "none"]
          /\ obs' = [obs EXCEPT !.activeRuns = 0]
          /\ UNCHANGED <<env, inTransit>>
       \/ /\ WriteFail
          /\ UNCHANGED <<live, env, inTransit, obs>>

\* Resume from `l`, the live record with any open question closed, as an
\* explicit resume does: a failed write keeps the monitor paused.
ResumeFrom(l) ==
    LET d == DiskView(disk)
        nextGen == live.gen + 1
        nextInFlight == (live.kind = "stream")
        nextSlot == IF nextInFlight /\ d.slot < MaxSlots THEN d.slot + 1 ELSE d.slot
        op == [op |-> "watch", watch |-> "active", inFlight |-> nextInFlight, slot |-> nextSlot]
        nextState == [d EXCEPT !.watch = "active", !.inFlight = nextInFlight, !.slot = nextSlot]
    IN
    \/ /\ WriteSuccess(op, nextState)
       /\ live' = [l EXCEPT !.watch = "active", !.inFlight = nextInFlight,
                             !.slot = nextSlot, !.gen = nextGen, !.upgrade = "none"]
       /\ inTransit' = IF nextInFlight THEN [gen |-> nextGen, slot |-> nextSlot] ELSE inTransit
       /\ obs' = IF nextInFlight
                 THEN [obs EXCEPT !.activeRuns = IF @ < 2 THEN @ + 1 ELSE 2, !.slotDeliveries = 0]
                 ELSE obs
       /\ UNCHANGED env
    \/ /\ WriteFail
       /\ live' = l
       /\ UNCHANGED <<env, inTransit, obs>>

ResumeMonitor ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "paused"
    /\ env.policy = "allow"
    /\ live.gen < MaxGen
    /\ ResumeFrom(live)

\* 10b. In ask mode with no rule, a menu Resume asks the person the start's
\* question about this pause; one question is open at a time.
AskResume ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "paused"
    /\ env.policy \in {"ask", "auto"}
    /\ ~live.askOpen
    /\ ~live.reviewOpen
    /\ live' = [live EXCEPT !.askOpen = TRUE, !.askGen = live.gen]
    /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* Yes (once or always): resumes only the same pause it asked about, and
\* only while the policy still lets the person decide. A stale Yes, or one
\* a deny now overrides, closes the question and the monitor stays paused.
ApproveResume ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.askOpen
    /\ LET closed == [live EXCEPT !.askOpen = FALSE, !.askGen = 0]
           samePause == live.askGen = live.gen \/ Mutant = "approve_stale_resume"
       IN
       IF live.watch = "paused" /\ samePause /\ env.policy \in {"ask", "auto", "allow"} /\ live.gen < MaxGen
       THEN ResumeFrom(closed)
       ELSE /\ live' = closed
            /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* 10c. In auto mode with no rule, a menu Resume starts one safety review of
\* this pause, off the loop; a second Resume while it runs starts none.
StartReview ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "paused"
    /\ env.policy = "auto"
    /\ ~live.reviewOpen
    /\ ~live.askOpen
    /\ live' = [live EXCEPT !.reviewOpen = TRUE, !.reviewGen = live.gen]
    /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* The reviewer answers, off the loop.
ReviewAnswer ==
    /\ live.reviewOpen
    /\ live.verdict = "none"
    /\ \E v \in Verdicts \ {"none"} : live' = [live EXCEPT !.verdict = v]
    /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* The loop applies the answer: a clear for the same pause, while the policy
\* the review ran under still holds, resumes it; anything else keeps it paused.
ReviewApply ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.reviewOpen
    /\ live.verdict # "none"
    /\ LET closed == [live EXCEPT !.reviewOpen = FALSE, !.reviewGen = 0, !.verdict = "none"]
           approves == live.verdict = "clear" \/ (Mutant = "resume_on_caution" /\ live.verdict = "caution")
       IN
       IF live.watch = "paused" /\ live.reviewGen = live.gen /\ approves /\ env.policy = "auto" /\ live.gen < MaxGen
       THEN ResumeFrom(closed)
       ELSE /\ live' = closed
            /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* No, Esc, or another approval taking the panel: the question closes.
RejectResume ==
    /\ live.askOpen
    /\ live' = [live EXCEPT !.askOpen = FALSE, !.askGen = 0]
    /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* 11. Cancellation / Stop: stop process first, confirm durable "stopped" before ack.
BeginStop ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch \in {"pending", "active", "paused"}
    /\ live' = [live EXCEPT !.watch = "stopping", !.inFlight = FALSE,
                            !.stopAcked = (Mutant = "ack_stop_before_durable"),
                            !.upgrade = "none"]
    /\ obs' = [obs EXCEPT !.activeRuns = 0]
    /\ UNCHANGED <<disk, committed, env, inTransit>>

CommitStop ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ ~live.needsReconcile
    /\ live.watch = "stopping"
    /\ LET d == DiskView(disk)
           op == [op |-> "watch", watch |-> "stopped", inFlight |-> FALSE, slot |-> d.slot]
           nextState == [d EXCEPT !.watch = "stopped", !.inFlight = FALSE]
       IN
       \/ /\ WriteSuccess(op, nextState)
          /\ live' = [live EXCEPT !.watch = "stopped", !.inFlight = FALSE, !.stopAcked = TRUE]
          /\ UNCHANGED <<env, inTransit, obs>>
       \/ /\ WriteFail
          /\ UNCHANGED <<live, env, inTransit, obs>>

\* 12. Delayed stale delivery from an earlier generation or after stop/pause/close/crash.
DeliverStale ==
    /\ inTransit.gen > 0
    /\ (live.sess # "S1" \/ env.owner # "p1" \/ live.needsReconcile \/
        live.watch # "active" \/ ~live.inFlight \/ inTransit.gen # live.gen)
    /\ inTransit' = NoMsg
    /\ IF Mutant = "accept_stale_delivery" THEN
           /\ obs' = [obs EXCEPT !.events = IF @ < 10 THEN @ + 1 ELSE 10,
                                 !.lastAcceptedGen = inTransit.gen]
           /\ UNCHANGED <<live, disk, committed, env>>
       ELSE
           /\ UNCHANGED <<live, disk, committed, env, obs>>

\* 13. Clean close of S1: stop running process and flush clean state under S1 lock.
CleanClose ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ IF ~live.needsReconcile /\ live.watch = "active" /\ live.inFlight THEN
           LET d == DiskView(disk)
               op == [op |-> "watch", watch |-> "active", inFlight |-> FALSE, slot |-> d.slot]
               nextState == [d EXCEPT !.watch = "active", !.inFlight = FALSE]
           IN
           \/ /\ WriteSuccess(op, nextState)
              /\ live' = ClearLive("none")
              /\ env' = [env EXCEPT !.owner = "none", !.busy = FALSE]
              /\ obs' = [obs EXCEPT !.activeRuns = 0]
              /\ UNCHANGED inTransit
           \/ /\ WriteFail
              /\ live' = ClearLive("none")
              /\ env' = [env EXCEPT !.owner = "none", !.busy = FALSE]
              /\ obs' = [obs EXCEPT !.activeRuns = 0]
              /\ UNCHANGED inTransit
       ELSE
           /\ live' = ClearLive("none")
           /\ env' = [env EXCEPT !.owner = "none", !.busy = FALSE]
           /\ obs' = [obs EXCEPT !.activeRuns = 0]
           /\ UNCHANGED <<disk, committed, inTransit>>

\* 14. Fork S1 into fresh session F: S1 keeps its record; F starts clean.
ForkSession ==
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ IF Mutant = "fork_restores" /\ ~live.needsReconcile /\ live.watch = "active" THEN
           /\ live' = [live EXCEPT !.sess = "F", !.upgrade = "none"]
           /\ env' = [env EXCEPT !.owner = "none", !.busy = FALSE]
           /\ UNCHANGED <<disk, committed, inTransit, obs>>
       ELSE IF ~live.needsReconcile /\ live.watch = "active" /\ live.inFlight THEN
           LET d == DiskView(disk)
               op == [op |-> "watch", watch |-> "active", inFlight |-> FALSE, slot |-> d.slot]
               nextState == [d EXCEPT !.watch = "active", !.inFlight = FALSE]
           IN
           \/ /\ WriteSuccess(op, nextState)
              /\ live' = ClearLive("F")
              /\ env' = [env EXCEPT !.owner = "none", !.busy = FALSE]
              /\ obs' = [obs EXCEPT !.activeRuns = 0]
              /\ UNCHANGED inTransit
           \/ /\ WriteFail
              /\ live' = ClearLive("F")
              /\ env' = [env EXCEPT !.owner = "none", !.busy = FALSE]
              /\ obs' = [obs EXCEPT !.activeRuns = 0]
              /\ UNCHANGED inTransit
       ELSE
           /\ live' = ClearLive("F")
           /\ env' = [env EXCEPT !.owner = "none", !.busy = FALSE]
           /\ obs' = [obs EXCEPT !.activeRuns = 0]
           /\ UNCHANGED <<disk, committed, inTransit>>

CloseFork ==
    /\ live.sess = "F"
    /\ live' = ClearLive("none")
    /\ UNCHANGED <<disk, committed, env, inTransit, obs>>

\* 15. Abrupt crash (`kill -9`): no flush, volatile state lost, lock released, disk unchanged.
Crash ==
    /\ live.sess \in {"S1", "F"}
    /\ live' = ClearLive("none")
    /\ env' = [env EXCEPT !.owner = IF live.sess = "S1" THEN "none" ELSE @, !.busy = FALSE]
    /\ obs' = [obs EXCEPT !.activeRuns = 0]
    /\ UNCHANGED <<disk, committed, inTransit>>

\* 16. Design B proactive journal compaction (atomic base replacement).
CompactJournal ==
    /\ Design = "B"
    /\ live.sess = "S1"
    /\ env.owner = "p1"
    /\ Len(disk.journal) > 0
    /\ \/ /\ disk' = [disk EXCEPT !.base = FoldJournal(disk.base, disk.journal), !.journal = <<>>]
          /\ UNCHANGED <<live, committed, env, inTransit, obs>>
       \/ /\ AllowFailures
          /\ IF Mutant = "b_compact_drops_journal" /\ FoldJournal(disk.base, disk.journal) # disk.base THEN
                 /\ disk' = [disk EXCEPT !.journal = <<>>]
                 /\ UNCHANGED <<live, committed, env, inTransit, obs>>
             ELSE
                 UNCHANGED vars

\* 17. Environment transitions: clock advance, policy change, busy work/subagents, p2 lock contention.
ClockAdvance ==
    /\ env.now < MaxTime
    /\ \E nextNow \in (env.now + 1)..MaxTime :
        /\ env' = [env EXCEPT !.now = nextNow]
        /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

PolicyChange ==
    /\ \E p \in Policies :
        /\ p # env.policy
        /\ env' = [env EXCEPT !.policy = p]
        /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

ToggleBusy ==
    /\ live.sess = "S1"
    /\ ~live.needsReconcile
    /\ env' = [env EXCEPT !.busy = ~@]
    /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

P2Acquire ==
    /\ env.owner = "none"
    /\ env' = [env EXCEPT !.owner = "p2"]
    /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

P2Release ==
    /\ env.owner = "p2"
    /\ env' = [env EXCEPT !.owner = "none"]
    /\ UNCHANGED <<live, disk, committed, inTransit, obs>>

\* Mutant-only real bug: post-unlock disk clear while p2 holds S1's exclusive lock.
PostUnlockWriteBug ==
    /\ Mutant = "write_without_owner"
    /\ env.owner = "p2"
    /\ disk.snap # EmptyState
    /\ disk' = [disk EXCEPT !.snap = EmptyState]
    /\ UNCHANGED <<live, committed, env, inTransit, obs>>

Next ==
    \/ ReopenSameSession
    \/ ReconcileReopen
    \/ DeliverLegacyData
    \/ RecordPendingStart
    \/ LaunchPending
    \/ DueTick
    \/ CompleteCmdRun
    \/ RequestAutoUpgrade
    \/ CancelAutoUpgrade
    \/ DrainSafeStreamForUpgrade
    \/ ExecuteUpgradeRelaunch
    \/ PauseMonitor
    \/ ResumeMonitor
    \/ AskResume
    \/ ApproveResume
    \/ RejectResume
    \/ StartReview
    \/ ReviewAnswer
    \/ ReviewApply
    \/ BeginStop
    \/ CommitStop
    \/ DeliverStale
    \/ CleanClose
    \/ ForkSession
    \/ CloseFork
    \/ Crash
    \/ CompactJournal
    \/ ClockAdvance
    \/ PolicyChange
    \/ ToggleBusy
    \/ P2Acquire
    \/ P2Release
    \/ PostUnlockWriteBug

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* State Invariants (purely over observable state and counts)              *)
(***************************************************************************)

StopConfirmedBeforeAck ==
    live.stopAcked => (DiskView(disk).watch = "stopped" /\ ~live.inFlight)

FailedWriteKeepsLastValid ==
    DiskView(disk) = committed

StorageBounded ==
    /\ (Design = "B" => Len(disk.journal) <= MaxJournal)
    /\ (Design \in {"A", "current"} => Len(disk.journal) = 0)

OneOwner ==
    /\ (live.sess = "S1" => env.owner = "p1")
    /\ (live.sess \in {"none", "F"} => env.owner # "p1")

ForkStartsClean ==
    live.sess = "F" => (live.watch = "none" /\ ~live.inFlight /\ ~live.legacyQueued)

OldRecordsAsDataOnly ==
    /\ obs.legacyDelivered <= 1
    /\ (DiskView(disk).kind = "legacy" => live.watch = "none" /\ ~live.inFlight)

ReminderNoProcess ==
    live.kind = "reminder" => ~live.inFlight

SingleActiveRun ==
    obs.activeRuns <= 1

PausedStoppedStayOff ==
    /\ (live.sess = "S1" /\ ~live.needsReconcile /\ DiskView(disk).watch = "stopped"
        => live.watch \in {"none", "stopped"} /\ ~live.inFlight)
    /\ (live.sess = "S1" /\ ~live.needsReconcile /\ DiskView(disk).watch = "paused"
        => live.watch \in {"paused", "stopping"} /\ ~live.inFlight)

(***************************************************************************)
(* Action Properties (purely over pre/post observable transitions)         *)
(***************************************************************************)

PendingRecordedBeforeLaunch ==
    [][ (~live.inFlight /\ live'.inFlight /\ live'.sess = "S1")
        => DiskView(disk).watch \in {"pending", "active", "paused"} ]_vars

OneOwnerWrites ==
    [][ (disk' # disk) => (env.owner = "p1" /\ live.sess = "S1") ]_vars

NoUnknownInFlightRestart ==
    [][ (live.sess = "S1" /\ live.needsReconcile /\
         (DiskView(disk).watch = "pending" \/ DiskView(disk).inFlight))
        => (live'.watch # "active" /\ ~live'.inFlight) ]_vars

RestoreOnlyPermittedSafeSameSession ==
    [][ (live.sess = "S1" /\ live.needsReconcile /\ live'.watch = "active")
        => /\ DiskView(disk).kind \in {"stream", "sched", "reminder"}
           /\ DiskView(disk).watch = "active"
           /\ ~DiskView(disk).inFlight
           /\ DiskView(disk).safe
           /\ env.policy = "allow" ]_vars

SafeWorkRestoredOnReopen ==
    [][ (live.sess = "S1" /\ live.needsReconcile /\ live'.sess = "S1" /\ ~live'.needsReconcile /\
         DiskView(disk).kind \in {"stream", "sched", "reminder"} /\
         DiskView(disk).watch = "active" /\ ~DiskView(disk).inFlight /\
         DiskView(disk).safe /\ env.policy = "allow")
        => live'.watch = "active" ]_vars

DeniedOrUncertainPaused ==
    [][ /\ (env.policy \in {"deny", "uncertain"} =>
            /\ ~(~live.inFlight /\ live'.inFlight)
            /\ obs'.reminderEvents = obs.reminderEvents
            /\ ~(live.watch \in {"none", "pending", "paused"} /\ live'.watch = "active"))
        /\ ((live.sess = "S1" /\ live.needsReconcile /\ live'.sess = "S1" /\ ~live'.needsReconcile /\
             DiskView(disk).kind \in {"stream", "sched", "reminder"} /\
             DiskView(disk).watch \in {"active", "pending"} /\
             (env.policy \in {"deny", "uncertain"} \/ ~DiskView(disk).safe \/
              DiskView(disk).inFlight \/ DiskView(disk).watch = "pending"))
            => (live'.watch = "paused" /\ ~live'.inFlight)) ]_vars

RemindersAreQuiet ==
    [][ (obs'.reminderEvents > obs.reminderEvents)
        => (live.sess = "S1" /\ ~live.needsReconcile /\ live.watch = "active" /\
            live.kind = "reminder" /\ env.now >= live.nextDue) ]_vars

PausedStoppedRemainOff ==
    [][ (live.sess = "S1" /\ live.needsReconcile /\ DiskView(disk).watch \in {"paused", "stopped"})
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
        => (live'.nextDue > env.now /\ DiskView(disk').nextDue > env.now) ]_vars

AutoUpgradeSafe ==
    [][ (obs'.restarts > obs.restarts)
        => /\ live.sess = "S1"
           /\ ~live.needsReconcile
           /\ ~env.busy
           /\ ~live.inFlight
           /\ obs.activeRuns = 0
           /\ live.watch \in {"none", "active", "paused", "stopped"}
           /\ (live.watch = "active" /\ live.kind = "stream" =>
                   live.safe /\ ~DiskView(disk).inFlight) ]_vars

\* A paused monitor resumes only under a policy that allows it, on the
\* person's Yes to a question asked about this same pause, or on a safety
\* review's clear for this same pause; a caution or an unavailable review
\* never resumes it. The model tells
\* pauses apart by generation; the code compares the exact definition and
\* drops an open question when its monitor resumes another way
\* (`monitor.Registry.completeResume`).
ResumeOnlyWithAuthority ==
    [][ (live.sess = "S1" /\ ~live.needsReconcile /\ live'.sess = "S1" /\
         live.watch = "paused" /\ live'.watch = "active")
        => (env.policy = "allow" \/
            (live.askOpen /\ live.askGen = live.gen /\ env.policy \in {"ask", "auto"}) \/
            (live.reviewOpen /\ live.reviewGen = live.gen /\ live.verdict = "clear" /\
             env.policy = "auto")) ]_vars

\* No user command or recovery transition restarts a stopped watch without an
\* ordinary new start from empty state (`RecordPendingStart`).
StoppedNeverRestarts ==
    [][ (live.watch = "stopped" \/ DiskView(disk).watch = "stopped")
        => /\ live'.watch \in {"none", "stopped"}
           /\ ~live'.inFlight
           /\ DiskView(disk').watch = "stopped"
           /\ ~DiskView(disk').inFlight
           /\ obs'.activeRuns = 0
           /\ obs'.events = obs.events
           /\ obs'.reminderEvents = obs.reminderEvents ]_vars
=============================================================================
