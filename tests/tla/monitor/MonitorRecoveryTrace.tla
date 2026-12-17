----------------------- MODULE MonitorRecoveryTrace -----------------------
(***************************************************************************)
(* Code -> Spec trace validation: replays a recorded run of the built fx   *)
(* against MonitorRecovery.tla Design A.                                   *)
(*                                                                         *)
(* MonitorRecoveryObserved is generated per test run by                    *)
(* tests/tla/drivers/monitor/driver.test.ts and defines `Observed`, a      *)
(* sequence of records:                                                    *)
(*   [op, kind, watch, inFlight, legacyDelivered, invokedAgent]            *)
(*                                                                         *)
(* NotAllMatched is a sentinel invariant: TLC reports it violated only     *)
(* when every recorded observation matched a valid Design A behavior that  *)
(* keeps all MonitorRecovery Design A invariants and action properties.    *)
(***************************************************************************)
EXTENDS MonitorRecovery, MonitorRecoveryObserved, Sequences

CONSTANT InitLegacy

ASSUME InitLegacy \in BOOLEAN /\ Len(Observed) >= 1

VARIABLE k

traceVars == <<vars, k>>

TraceInit ==
    /\ Init
    /\ env.policy = "allow"
    /\ disk.snap = (IF InitLegacy THEN LegacyState ELSE EmptyState)
    /\ k = 0

Observable(o) ==
    \/ /\ o.op = "open"
       /\ ReopenSameSession
    \/ /\ o.op = "start"
       /\ RecordPendingStart
       /\ live'.kind = o.kind
       /\ live'.safe = TRUE
    \/ /\ o.op = "settled"
       /\ live.sess = "S1"
       /\ ~live.needsReconcile
       /\ ~live.legacyQueued
       /\ live.watch = o.watch
       /\ live.inFlight = o.inFlight
       /\ (o.watch = "active" => live.kind = o.kind)
       /\ obs.legacyDelivered = o.legacyDelivered
       /\ (~o.invokedAgent \/ o.legacyDelivered > 0)
       /\ UNCHANGED vars
    \/ /\ o.op = "stop"
       /\ CommitStop
       /\ live'.watch = "stopped"
       /\ live'.stopAcked
    \/ /\ o.op = "close"
       /\ CleanClose

Hidden ==
    \/ ReconcileReopen
    \/ DeliverLegacyData
    \/ LaunchPending
    \/ (live.kind = "sched" /\ CompleteCmdRun)
    \/ (k < Len(Observed) /\ Observed[k + 1].op = "stop" /\ BeginStop)

TraceNext ==
    \/ /\ k < Len(Observed)
       /\ Observable(Observed[k + 1])
       /\ k' = k + 1
    \/ /\ Hidden
       /\ UNCHANGED k

TraceSpec == TraceInit /\ [][TraceNext]_traceVars

NotAllMatched == k < Len(Observed)
=============================================================================
