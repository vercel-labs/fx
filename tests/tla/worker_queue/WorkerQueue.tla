---------------------------- MODULE WorkerQueue ----------------------------
\* The queue between an agent's worker thread and the UI loop
\* (`src/core/agent/event_queue.zig`, `src/core/agent/worker_runtime.zig`
\* `worker_events`). The worker pushes events; a drain on the UI loop
\* (`src/core/app/app_worker_runtime.zig` `drainEvents`) takes them, handles
\* zero to `Budget` of them, as a time budget or a blocked event stops it, and
\* gives back the rest for the next drain. A drain handles none when its
\* pass does not guarantee it an event and the first one's cost estimate
\* does not fit the budget left (`DrainAllowance.fitting_ns`).
\*
\* A drain decides whether to drop each event of a turn segment the user
\* cancelled from what its take saw (`segmentInterrupted`): the segment's
\* end, when pushed, is among the events it took.
\*
\* Design:
\*   "current"  take every event; give back the rest by copying them ahead of
\*              the events pushed during the drain (`insertSlice` at 0): the
\*              copy is the backlog. Each drain scans its whole batch again.
\*   "held"     take every event; give back the taken list itself, with the
\*              handled ones before its start, and copy only the events pushed
\*              during the drain after them. A drain scans only the events no
\*              earlier drain scanned (`HeadSegmentProgress`).
\*   "bounded"  take at most Budget events from the head of the queue.
\*
\* Mutant:
\*   "first-stop-drops-scan"  a drain that handles none gives back no scan,
\*              so the next drain scans the whole batch again: fx before
\*              `SegmentScan.progressFrom` carried a scan that began at the
\*              first event, when that event begins a prompt.
\*
\* `work` is what the last give-back copied, and `scanWork` what the last
\* take scanned, in events. A segment that starts inside a batch is scanned
\* once from its first event; the model leaves that scan out. `act` names the last step for the driver in
\* `tests/tla/drivers/worker_queue/`.

EXTENDS Naturals, Sequences

CONSTANTS Design, Mutant, MaxEvents, Budget, MaxPushes

VARIABLES pushed, queue, batch, seen, seenAll, done, work, scanned, scanWork, pushes, act

vars == <<pushed, queue, batch, seen, seenAll, done, work, scanned, scanWork, pushes, act>>

Kinds == {"work", "end", "end_cancelled"}

\* The segment of the event at index i: the number of ends before it.
SegOf(i) == Len(SelectSeq(SubSeq(pushed, 1, i - 1), LAMBDA e : e # "work"))
Cancelled(seg, upto) ==
    \E j \in 1..upto : pushed[j] = "end_cancelled" /\ SegOf(j) = seg
Min(a, b) == IF a < b THEN a ELSE b

Init ==
    /\ pushed = <<>>
    /\ queue = <<>>
    /\ batch = <<>>
    /\ seen = 0
    /\ seenAll = 0
    /\ done = <<>>
    /\ work = 0
    /\ scanned = 0
    /\ scanWork = 0
    /\ pushes = 0
    /\ act = [name |-> "Init"]

Push(kind) ==
    /\ Len(pushed) < MaxEvents
    /\ pushes < MaxPushes
    /\ pushed' = Append(pushed, kind)
    /\ queue' = Append(queue, Len(pushed) + 1)
    /\ pushes' = pushes + 1
    /\ act' = [name |-> "Push", kind |-> kind]
    /\ UNCHANGED <<batch, seen, seenAll, done, work, scanned, scanWork>>

\* A drain takes its batch and scans what it must. `scanned` counts the
\* waiting events, from the head, that an earlier drain already scanned.
Take ==
    /\ batch = <<>>
    /\ queue # <<>>
    /\ LET n == IF Design = "bounded" THEN Min(Len(queue), Budget) ELSE Len(queue)
           taken == SubSeq(queue, 1, n)
       IN /\ batch' = taken
          /\ seen' = taken[n]
          /\ seenAll' = Len(pushed)
          /\ queue' = SubSeq(queue, n + 1, Len(queue))
          /\ scanWork' = IF Design = "held" THEN n - Min(scanned, n) ELSE n
          /\ scanned' = n
    /\ work' = 0
    /\ pushes' = 0
    /\ act' = [name |-> "Take"]
    /\ UNCHANGED <<pushed, done>>

\* Handle k events of the batch (none, or up to the budget), then give back
\* the rest ahead of the events pushed during the drain.
Handle(k) ==
    /\ batch # <<>>
    /\ k <= Budget /\ k <= Len(batch)
    /\ done' = done \o [m \in 1..k |->
                   <<batch[m], Cancelled(SegOf(batch[m]), seen),
                     Cancelled(SegOf(batch[m]), seenAll)>>]
    /\ LET rest == SubSeq(batch, k + 1, Len(batch))
       IN /\ queue' = IF Mutant = "append-back" THEN queue \o rest ELSE rest \o queue
          /\ work' = IF Design = "held" THEN Len(queue) ELSE Len(rest)
          /\ scanned' = IF Mutant = "first-stop-drops-scan" /\ k = 0 THEN 0 ELSE scanned - k
    /\ batch' = <<>>
    /\ act' = [name |-> "Handle", k |-> k]
    /\ UNCHANGED <<pushed, seen, seenAll, scanWork, pushes>>

Next ==
    \/ \E kind \in Kinds : Push(kind)
    \/ Take
    \/ \E k \in 0..Budget : Handle(k)
    \* The worker is done and the queue is empty: nothing more happens.
    \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

\* Every pushed event is handled once, in the order it was pushed.
InOrder == \A m \in DOMAIN done : done[m][1] = m

\* No event is lost: each is handled, or waits in the batch or the queue,
\* in order.
NoLoss ==
    LET waiting == batch \o queue
    IN /\ Len(done) + Len(waiting) = Len(pushed)
       /\ \A m \in DOMAIN waiting : waiting[m] = Len(done) + m

\* A drop is decided from every event pushed before the take, as today:
\* the decision from what the take saw equals the one from everything pushed.
SameDecisions == \A m \in DOMAIN done : done[m][2] = done[m][3]

\* A give-back copies at most what the worker pushed since the take
\* (`pushes`, at most MaxPushes per drain), and never the backlog.
BoundedCopy == work <= MaxPushes

\* A take scans at most what the worker pushed since the last take.
BoundedScan == scanWork <= MaxPushes
=============================================================================
