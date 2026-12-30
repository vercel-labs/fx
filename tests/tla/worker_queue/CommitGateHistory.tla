------------------------- MODULE CommitGateHistory -------------------------
\* History-snapshot and commit-gate protocol between an agent's worker thread
\* and the UI main loop (`src/core/agent/worker_runtime.zig`: `admitPrompt`,
\* `postMailWith`, `enqueuePromptLocked`, `propagateHistoryTurn`,
\* `pushOwnedEvent`, `finishProcessing`, `acknowledgeFinishCommittedTurn`,
\* `commitGateHeldHeadLocked`, and `takeNextPromptLocked`).
\*
\* The worker runs one turn at a time. When a turn ends with a history entry it
\* propagates the turn to any already-queued prompts (`Propagate`), pushes its
\* `finish_prompt` event to the FIFO `finishQueue` (`PushFinish`), and drops
\* active processing (`FinishProcessing`), demoting any still-queued
\* `.active_turn` entries for that turn to `.continuation`. The UI main loop
\* drains `finishQueue` in order (`AckFinish`), appending each turn to
\* `committed` and propagating it to the worker's queue while `owed > 0`.
\* Prompt admission snapshots `committed` on the same UI main loop that runs
\* `AckFinish`, so snapshot-plus-admit is atomic with respect to `AckFinish`
\* while interleaving freely with worker steps.
\*
\* Under the fixed protocol (`Bug = "none"`):
\*   1. `Propagate` unconditionally records `propagatedUnpushed = TRUE` until
\*      `PushFinish` pushes the finish event (even when the queue is non-empty,
\*      in case a queued prompt is removed before `PushFinish` and empties the
\*      queue), so a prompt arriving to an empty queue in the
\*      `Propagate -> PushFinish` gap counts that finish in `owed`.
\*   2. `Propagate` closes direct steering (`directSteeringClosed = TRUE`) and
\*      marks `turnHistoryPropagated = TRUE`; `AdmitInteractive` and `PostMail`
\*      do not join a turn as `.active_turn` once steering is closed or history
\*      has been propagated.
\*   3. `CommitGateHeld` holds every non-`.active_turn` head (both `.ordinary`
\*      and `.continuation`) while `unackedFinishes > 0`.
\*
\* Planted defects (`Bug`):
\*   "none"                   fixed protocol.
\*   "a_gap"                  `Propagate` omits `propagatedUnpushed`, leaving
\*                            `owed` short by 1 for a prompt admitted to an
\*                            empty queue before `PushFinish`.
\*   "queue_emptied_gap"      `Propagate` sets `propagatedUnpushed` only when
\*                            `queue = <<>>`, leaving `owed` short by 1 if a
\*                            queued prompt is removed and empties the queue
\*                            between `Propagate` and `PushFinish`.
\*   "b_steer_after_close"    `AdmitInteractive` ignores `directSteeringClosed`
\*                            and `turnHistoryPropagated`, admitting as
\*                            `.active_turn` with `owed = 0` before
\*                            `FinishProcessing` demotes it to `.continuation`.
\*   "no_close_on_propagate"  `AdmitInteractive` checks `directSteeringClosed`,
\*                            but `Propagate` does not set it (e.g. a failed
\*                            turn skipping `.finalizing`).
\*   "double_propagate"       `AckFinish` ignores `owed = 0` and propagates
\*                            into a queue that already received the turn.
\*   "ordinary_bypass"        `CommitGateHeld` allows an `.ordinary` head with
\*                            `owed = 0` to start while `unackedFinishes > 0`.

EXTENDS Naturals, Sequences

CONSTANTS Bug, MaxTurns, MaxQueue, TrackWitness

VARIABLES
    workerPhase,
    activeTurn,
    nextTurn,
    explicitlyCancelled,
    directSteeringClosed,
    turnHistoryPropagated,
    propagatedUnpushed,
    closedViaFinalizing,
    queue,
    queuedHistory,
    owed,
    finishQueue,
    committed,
    finished,
    jobHistory,
    jobExpected,
    jobStartUnacked,
    sawGapPropagatePush,
    sawGapPushFinish

vars == <<
    workerPhase, activeTurn, nextTurn,
    explicitlyCancelled, directSteeringClosed,
    turnHistoryPropagated, propagatedUnpushed, closedViaFinalizing,
    queue, queuedHistory, owed,
    finishQueue, committed, finished,
    jobHistory, jobExpected, jobStartUnacked,
    sawGapPropagatePush, sawGapPushFinish
>>

Bugs == {
    "none",
    "a_gap",
    "queue_emptied_gap",
    "b_steer_after_close",
    "no_close_on_propagate",
    "double_propagate",
    "ordinary_bypass"
}

Phases == {"idle", "running", "finalizing", "propagated", "pushed"}
Deliveries == {"ordinary", "continuation", "active_turn"}
Gaps == {"none", "prop_push_cancel", "push_finish_closed"}
TurnIds == 1..MaxTurns

Prompt == [
    id: TurnIds,
    delivery: Deliveries,
    target: 0..MaxTurns,
    admittedGap: Gaps
]

unackedFinishes == Len(finishQueue)

HasActiveTurnEntry(tid) ==
    \E i \in DOMAIN queue :
        queue[i].delivery = "active_turn" /\ queue[i].target = tid

OlderMailWaits ==
    \E i \in DOMAIN queue :
        ~(queue[i].delivery = "active_turn" /\ queue[i].target = activeTurn)

SteeringClosedForAdmit ==
    IF Bug = "b_steer_after_close" THEN FALSE
    ELSE IF Bug = "no_close_on_propagate" THEN directSteeringClosed
    ELSE directSteeringClosed \/ turnHistoryPropagated

CommitGateHeld ==
    /\ unackedFinishes > 0
    /\ queue # <<>>
    /\ IF Bug = "ordinary_bypass"
       THEN queue[1].delivery = "continuation" \/ owed > 0
       ELSE queue[1].delivery # "active_turn"

IsStrictlyAscending(s) ==
    Len(s) >= 2 => \A i \in 1..(Len(s) - 1) : s[i] < s[i + 1]

OwedForNewHead(delivery) ==
    IF delivery = "active_turn"
    THEN 0
    ELSE unackedFinishes + (IF propagatedUnpushed THEN 1 ELSE 0)

AdmittedGap(isInteractive) ==
    IF ~TrackWitness \/ ~isInteractive THEN "none"
    ELSE IF workerPhase = "propagated" /\ explicitlyCancelled THEN "prop_push_cancel"
    ELSE IF workerPhase = "pushed" /\ directSteeringClosed /\ closedViaFinalizing /\ unackedFinishes > 0 THEN "push_finish_closed"
    ELSE "none"

Enqueue(delivery, target, gap) ==
    LET p == [id |-> nextTurn, delivery |-> delivery, target |-> target, admittedGap |-> gap]
    IN /\ queue' = Append(queue, p)
       /\ nextTurn' = nextTurn + 1
       /\ IF queue = <<>>
          THEN /\ queuedHistory' = committed
               /\ owed' = OwedForNewHead(delivery)
          ELSE /\ queuedHistory' = queuedHistory
               /\ owed' = owed

Init ==
    /\ Bug \in Bugs
    /\ MaxTurns \in Nat /\ MaxTurns >= 1
    /\ MaxQueue \in Nat /\ MaxQueue >= 1
    /\ TrackWitness \in BOOLEAN
    /\ workerPhase = "idle"
    /\ activeTurn = 0
    /\ nextTurn = 1
    /\ explicitlyCancelled = FALSE
    /\ directSteeringClosed = FALSE
    /\ turnHistoryPropagated = FALSE
    /\ propagatedUnpushed = FALSE
    /\ closedViaFinalizing = FALSE
    /\ queue = <<>>
    /\ queuedHistory = <<>>
    /\ owed = 0
    /\ finishQueue = <<>>
    /\ committed = <<>>
    /\ finished = <<>>
    /\ jobHistory = <<>>
    /\ jobExpected = <<>>
    /\ jobStartUnacked = 0
    /\ sawGapPropagatePush = FALSE
    /\ sawGapPushFinish = FALSE

\* Worker dequeues the head prompt when idle and not held by the commit gate.
StartTurn ==
    /\ workerPhase = "idle"
    /\ queue # <<>>
    /\ ~CommitGateHeld
    /\ LET head == Head(queue)
           rest == Tail(queue)
           h == queuedHistory
       IN /\ workerPhase' = "running"
          /\ activeTurn' = head.id
          /\ queue' = rest
          /\ queuedHistory' = IF rest = <<>> THEN <<>> ELSE h
          /\ jobHistory' = h
          /\ jobExpected' = finished
          /\ jobStartUnacked' = unackedFinishes
          /\ explicitlyCancelled' = FALSE
          /\ directSteeringClosed' = FALSE
          /\ turnHistoryPropagated' = FALSE
          /\ propagatedUnpushed' = FALSE
          /\ closedViaFinalizing' = FALSE
          /\ sawGapPropagatePush' = (sawGapPropagatePush \/
               (TrackWitness /\ head.admittedGap = "prop_push_cancel"
                /\ Len(finished) >= 1 /\ h = finished
                /\ IsStrictlyAscending(h) /\ unackedFinishes = 0))
          /\ sawGapPushFinish' = (sawGapPushFinish \/
               (TrackWitness /\ head.admittedGap = "push_finish_closed"
                /\ Len(finished) >= 1 /\ h = finished
                /\ IsStrictlyAscending(h) /\ unackedFinishes = 0))
    /\ UNCHANGED <<nextTurn, owed, finishQueue, committed, finished>>

\* Active turn consumes all queued `.active_turn` steering targeting it.
ConsumeSteering ==
    /\ workerPhase = "running"
    /\ ~explicitlyCancelled
    /\ ~directSteeringClosed
    /\ HasActiveTurnEntry(activeTurn)
    /\ LET kept == SelectSeq(queue, LAMBDA p : ~(p.delivery = "active_turn" /\ p.target = activeTurn))
       IN /\ queue' = kept
          /\ queuedHistory' = IF kept = <<>> THEN <<>> ELSE queuedHistory
    /\ UNCHANGED <<
         workerPhase, activeTurn, nextTurn,
         explicitlyCancelled, directSteeringClosed,
         turnHistoryPropagated, propagatedUnpushed, closedViaFinalizing,
         owed, finishQueue, committed, finished,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* Explicit user cancellation requested while the turn is running.
RequestCancel ==
    /\ workerPhase = "running"
    /\ ~explicitlyCancelled
    /\ explicitlyCancelled' = TRUE
    /\ UNCHANGED <<
         workerPhase, activeTurn, nextTurn,
         directSteeringClosed, turnHistoryPropagated,
         propagatedUnpushed, closedViaFinalizing,
         queue, queuedHistory, owed,
         finishQueue, committed, finished,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* Finalizing steering boundary finds no pending steering and closes direct
\* steering for the active turn (`worker_runtime.zig` `.finalizing` boundary).
CloseSteering ==
    /\ workerPhase = "running"
    /\ ~explicitlyCancelled
    /\ ~directSteeringClosed
    /\ ~HasActiveTurnEntry(activeTurn)
    /\ workerPhase' = "finalizing"
    /\ directSteeringClosed' = TRUE
    /\ closedViaFinalizing' = TrackWitness
    /\ UNCHANGED <<
         activeTurn, nextTurn, explicitlyCancelled,
         turnHistoryPropagated, propagatedUnpushed,
         queue, queuedHistory, owed,
         finishQueue, committed, finished,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* Worker propagates the finishing turn's history into the queue if non-empty,
\* and records `propagatedUnpushed` unconditionally under the fix (so an empty
\* queue created by removing queued prompts before `PushFinish` still accounts
\* for this finish). Reachable from `"running"` (cancelled/failed turn skipping
\* `.finalizing`) or `"finalizing"`.
Propagate ==
    /\ workerPhase \in {"running", "finalizing"}
    /\ workerPhase' = "propagated"
    /\ queuedHistory' = IF queue # <<>> THEN Append(queuedHistory, activeTurn) ELSE queuedHistory
    /\ propagatedUnpushed' = IF Bug = "a_gap" THEN FALSE
                             ELSE IF Bug = "queue_emptied_gap" THEN (queue = <<>>)
                             ELSE TRUE
    /\ turnHistoryPropagated' = TRUE
    /\ directSteeringClosed' = IF Bug = "no_close_on_propagate" THEN directSteeringClosed ELSE TRUE
    /\ finished' = Append(finished, activeTurn)
    /\ UNCHANGED <<
         activeTurn, nextTurn, explicitlyCancelled, closedViaFinalizing,
         queue, owed, finishQueue, committed,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* Worker pushes the turn's `finish_prompt` event to the FIFO event queue.
PushFinish ==
    /\ workerPhase = "propagated"
    /\ workerPhase' = "pushed"
    /\ finishQueue' = Append(finishQueue, activeTurn)
    /\ propagatedUnpushed' = FALSE
    /\ UNCHANGED <<
         activeTurn, nextTurn, explicitlyCancelled,
         directSteeringClosed, turnHistoryPropagated, closedViaFinalizing,
         queue, queuedHistory, owed, committed, finished,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* Worker ends active processing and demotes leftover `.active_turn` entries
\* for `activeTurn` to `.continuation`.
FinishProcessing ==
    /\ workerPhase = "pushed"
    /\ queue' = [i \in DOMAIN queue |->
                   IF queue[i].delivery = "active_turn" /\ queue[i].target = activeTurn
                   THEN [queue[i] EXCEPT !.delivery = "continuation", !.target = 0]
                   ELSE queue[i]]
    /\ workerPhase' = "idle"
    /\ activeTurn' = 0
    /\ explicitlyCancelled' = FALSE
    /\ directSteeringClosed' = FALSE
    /\ turnHistoryPropagated' = FALSE
    /\ propagatedUnpushed' = FALSE
    /\ closedViaFinalizing' = FALSE
    /\ jobHistory' = <<>>
    /\ jobExpected' = <<>>
    /\ jobStartUnacked' = 0
    /\ UNCHANGED <<
         nextTurn, queuedHistory, owed, finishQueue, committed, finished,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* UI main loop commits the oldest pushed finish and acknowledges it.
AckFinish ==
    /\ finishQueue # <<>>
    /\ LET t == Head(finishQueue)
           shouldPropagate == unackedFinishes > 0 /\ (owed > 0 \/ Bug = "double_propagate")
       IN /\ finishQueue' = Tail(finishQueue)
          /\ committed' = Append(committed, t)
          /\ queuedHistory' = IF shouldPropagate /\ queue # <<>>
                              THEN Append(queuedHistory, t)
                              ELSE queuedHistory
          /\ owed' = IF owed > 0 THEN owed - 1 ELSE 0
    /\ UNCHANGED <<
         workerPhase, activeTurn, nextTurn,
         explicitlyCancelled, directSteeringClosed,
         turnHistoryPropagated, propagatedUnpushed, closedViaFinalizing,
         queue, finished,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* Interactive admission (`admitPrompt` with `steer_if_active = true`).
AdmitInteractive ==
    /\ nextTurn <= MaxTurns
    /\ Len(queue) < MaxQueue
    /\ LET canJoin == /\ workerPhase # "idle"
                      /\ activeTurn # 0
                      /\ ~explicitlyCancelled
                      /\ ~SteeringClosedForAdmit
                      /\ ~OlderMailWaits
           delivery == IF canJoin THEN "active_turn"
                       ELSE IF OlderMailWaits THEN "continuation"
                       ELSE "ordinary"
           target == IF canJoin THEN activeTurn ELSE 0
       IN Enqueue(delivery, target, AdmittedGap(TRUE))
    /\ UNCHANGED <<
         workerPhase, activeTurn,
         explicitlyCancelled, directSteeringClosed,
         turnHistoryPropagated, propagatedUnpushed, closedViaFinalizing,
         finishQueue, committed, finished,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* Ordinary admission (`admitPrompt` with `steer_if_active = false`).
AdmitOrdinary ==
    /\ nextTurn <= MaxTurns
    /\ Len(queue) < MaxQueue
    /\ Enqueue("ordinary", 0, AdmittedGap(FALSE))
    /\ UNCHANGED <<
         workerPhase, activeTurn,
         explicitlyCancelled, directSteeringClosed,
         turnHistoryPropagated, propagatedUnpushed, closedViaFinalizing,
         finishQueue, committed, finished,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* Child mail admission (`postMailWith`).
PostMail ==
    /\ nextTurn <= MaxTurns
    /\ Len(queue) < MaxQueue
    /\ LET joins == /\ workerPhase # "idle"
                    /\ activeTurn # 0
                    /\ ~directSteeringClosed
                    /\ ~explicitlyCancelled
                    /\ ~OlderMailWaits
           delivery == IF joins THEN "active_turn" ELSE "continuation"
           target == IF joins THEN activeTurn ELSE 0
       IN Enqueue(delivery, target, AdmittedGap(FALSE))
    /\ UNCHANGED <<
         workerPhase, activeTurn,
         explicitlyCancelled, directSteeringClosed,
         turnHistoryPropagated, propagatedUnpushed, closedViaFinalizing,
         finishQueue, committed, finished,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

\* Removal of a queued prompt (e.g. retracted/dropped queued entry in
\* `worker_runtime.zig`), clearing `queuedHistory` if the queue becomes empty.
RemoveQueued ==
    /\ queue # <<>>
    /\ \E i \in DOMAIN queue :
         LET rest == SubSeq(queue, 1, i - 1) \o SubSeq(queue, i + 1, Len(queue))
         IN /\ queue' = rest
            /\ queuedHistory' = IF rest = <<>> THEN <<>> ELSE queuedHistory
    /\ UNCHANGED <<
         workerPhase, activeTurn, nextTurn,
         explicitlyCancelled, directSteeringClosed,
         turnHistoryPropagated, propagatedUnpushed, closedViaFinalizing,
         owed, finishQueue, committed, finished,
         jobHistory, jobExpected, jobStartUnacked,
         sawGapPropagatePush, sawGapPushFinish
       >>

Done ==
    /\ nextTurn > MaxTurns
    /\ workerPhase = "idle"
    /\ queue = <<>>
    /\ finishQueue = <<>>

Next ==
    \/ StartTurn
    \/ ConsumeSteering
    \/ RemoveQueued
    \/ RequestCancel
    \/ CloseSteering
    \/ Propagate
    \/ PushFinish
    \/ FinishProcessing
    \/ AckFinish
    \/ AdmitInteractive
    \/ AdmitOrdinary
    \/ PostMail
    \/ (Done /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ workerPhase \in Phases
    /\ activeTurn \in 0..MaxTurns
    /\ (workerPhase = "idle") = (activeTurn = 0)
    /\ nextTurn \in 1..(MaxTurns + 1)
    /\ explicitlyCancelled \in BOOLEAN
    /\ directSteeringClosed \in BOOLEAN
    /\ turnHistoryPropagated \in BOOLEAN
    /\ propagatedUnpushed \in BOOLEAN
    /\ closedViaFinalizing \in BOOLEAN
    /\ queue \in Seq(Prompt)
    /\ Len(queue) <= MaxQueue
    /\ queuedHistory \in Seq(TurnIds)
    /\ (queue = <<>>) => (queuedHistory = <<>>)
    /\ owed \in 0..(MaxTurns + 1)
    /\ finishQueue \in Seq(TurnIds)
    /\ committed \in Seq(TurnIds)
    /\ finished \in Seq(TurnIds)
    /\ jobHistory \in Seq(TurnIds)
    /\ jobExpected \in Seq(TurnIds)
    /\ jobStartUnacked \in 0..MaxTurns
    /\ sawGapPropagatePush \in BOOLEAN
    /\ sawGapPushFinish \in BOOLEAN

\* Committed history plus in-flight unacked finishes (and an unpushed propagated
\* turn) always equals the sequence of turns that completed propagation.
LedgerConsistent ==
    committed \o finishQueue \o (IF workerPhase = "propagated" THEN <<activeTurn>> ELSE <<>>) = finished

\* Every turn that finished before the active turn started is in `jobHistory`.
NoMissingHistory ==
    activeTurn # 0 =>
        \A i \in DOMAIN jobExpected :
            \E j \in DOMAIN jobHistory : jobHistory[j] = jobExpected[i]

\* No turn ID appears twice in `jobHistory`.
NoDuplicateHistory ==
    activeTurn # 0 =>
        \A i, j \in DOMAIN jobHistory :
            i # j => jobHistory[i] # jobHistory[j]

\* Turn IDs in `jobHistory` are strictly ascending.
HistoryInOrder ==
    activeTurn # 0 => IsStrictlyAscending(jobHistory)

\* `jobHistory` equals the exact sequence of all prior finished turns (which
\* equals `committed` at turn start whenever `CommitBeforeNextTurn` holds).
ExactHistory ==
    activeTurn # 0 => jobHistory = jobExpected

\* `owed` never exceeds the unacknowledged finishes plus any unpushed propagated
\* finish waiting to be pushed.
OwedBounded ==
    owed <= unackedFinishes + (IF propagatedUnpushed THEN 1 ELSE 0)

\* No turn starts while any pushed finish remains unacknowledged.
CommitBeforeNextTurn ==
    activeTurn # 0 => jobStartUnacked = 0

\* Reachability witness (expected to be violated by the witness config): both a
\* prompt admitted in the `Propagate -> PushFinish` gap after cancel and one
\* admitted in the `PushFinish -> FinishProcessing` gap after `.finalizing`
\* close execute with the exact full ordered history of all prior finished turns.
NoBothGapsWitness ==
    ~(sawGapPropagatePush /\ sawGapPushFinish)

=============================================================================
