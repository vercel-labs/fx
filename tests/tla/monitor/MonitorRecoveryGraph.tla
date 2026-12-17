----------------------- MODULE MonitorRecoveryGraph -----------------------
(***************************************************************************)
(* Focused graph wrapper around MonitorRecovery (Design A) for Spec -> Code*)
(* walks using tests/tla/drivers/graph.mjs (`loadGraph` / `walkGraph`).    *)
(*                                                                         *)
(* Exercises the driver-observable Design A slice:                         *)
(*   open / start(reminder|sched) / close / reopen / stop / close / reopen *)
(* and the legacy-record path:                                             *)
(*   open(legacy) -> auto deliver_legacy -> close -> reopen.               *)
(*                                                                         *)
(* Does not modify MonitorRecovery.tla or any verdict in check.sh.         *)
(***************************************************************************)
EXTENDS MonitorRecovery

CONSTANT InitLegacy

ASSUME InitLegacy \in BOOLEAN

VARIABLE act

graphVars == <<vars, act>>

GraphInit ==
    /\ Init
    /\ env.policy = "allow"
    /\ disk.snap = (IF InitLegacy THEN LegacyState ELSE EmptyState)
    /\ act = [name |-> "Init"]

\* Driver-driven steps.
GraphOpen ==
    /\ ReopenSameSession
    /\ act' = [name |-> "open"]

GraphStart(k) ==
    /\ RecordPendingStart
    /\ live'.kind = k
    /\ live'.safe = TRUE
    /\ act' = [name |-> "start", kind |-> k]

GraphClose ==
    /\ live.sess = "S1" /\ ~live.needsReconcile /\ ~live.legacyQueued
    /\ live.watch \in {"none", "active", "stopped"} /\ ~live.inFlight
    /\ CleanClose
    /\ act' = [name |-> "close"]

GraphStop ==
    /\ live.sess = "S1" /\ ~live.needsReconcile /\ live.watch = "active" /\ ~live.inFlight
    /\ BeginStop
    /\ act' = [name |-> "stop"]

\* Auto-settled steps that fx performs on its own before going quiet.
GraphReconcile ==
    /\ ReconcileReopen
    /\ act' = [name |-> "reconcile"]

GraphDeliverLegacy ==
    /\ DeliverLegacyData
    /\ act' = [name |-> "deliver_legacy"]

GraphLaunch ==
    /\ LaunchPending
    /\ act' = [name |-> "launch"]

GraphComplete ==
    /\ live.kind = "sched"
    /\ CompleteCmdRun
    /\ act' = [name |-> "complete"]

GraphCommitStop ==
    /\ CommitStop
    /\ act' = [name |-> "commit_stop"]

GraphNext ==
    \/ GraphOpen
    \/ GraphStart("reminder")
    \/ GraphStart("sched")
    \/ GraphClose
    \/ GraphStop
    \/ GraphReconcile
    \/ GraphDeliverLegacy
    \/ GraphLaunch
    \/ GraphComplete
    \/ GraphCommitStop

GraphSpec == GraphInit /\ [][GraphNext]_graphVars
=============================================================================
