----------------------- MODULE MonitorRecoveryGraph -----------------------
(***************************************************************************)
(* Focused graph wrapper around MonitorRecovery (Design = "design") for    *)
(* Spec -> Code walks using tests/tla/drivers/graph.mjs (`loadGraph` /     *)
(* `walkGraph`).                                                           *)
(*                                                                         *)
(* Exercises the driver-observable slice in full-access mode with the      *)
(* local placement, as the driver runs fx:                                 *)
(*   open / start(reminder|sched) / close / reopen / stop / close / reopen *)
(* and the legacy-record path, where an older record, which holds no      *)
(* approval, stays untouched and starts nothing:                           *)
(*   open(legacy) -> auto reconcile -> close -> reopen.                    *)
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
    /\ env.mode = "full"
    /\ env.place = "local"
    /\ disk = (IF InitLegacy THEN LegacyState ELSE EmptyState)
    /\ act = [name |-> "Init"]

\* Driver-driven steps.
GraphOpen ==
    /\ ReopenSameSession
    /\ act' = [name |-> "open"]

GraphStart(k) ==
    /\ RecordPendingStart
    /\ live'.kind = k
    /\ act' = [name |-> "start", kind |-> k]

GraphClose ==
    /\ live.sess = "S1" /\ ~live.needsReconcile
    /\ live.watch \in {"none", "active", "stopped"}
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
    \/ GraphLaunch
    \/ GraphComplete
    \/ GraphCommitStop

GraphSpec == GraphInit /\ [][GraphNext]_graphVars
=============================================================================
