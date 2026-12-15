---------------------------- MODULE SandboxSweep ----------------------------
(***************************************************************************)
(* Ownership, cleanup sweep, and remove rules for `fx sandbox` (PR 6).     *)
(*                                                                         *)
(* Rules:                                                                  *)
(* - fx identifies its own sandboxes only by their host-keyed name prefix  *)
(*   (`fxs-<host8>-`). It never removes `fxa-*`, `fxc-base-*`, or another  *)
(*   user's `fxs-<other>-*` sandboxes (`OnlyOwnPrefixRemoved`).            *)
(* - Neither the automatic sweep nor `fx sandbox remove --gone` ever       *)
(*   removes a running sandbox whose worktree and owner are still live     *)
(*   (`LiveWorktreeProtected`).                                            *)
(* - No sweep or remove deletes a sandbox while a command holds its lock   *)
(*   (`BusyProtected`).                                                    *)
(* - Every removal passes `--delete-orphan-snapshots`, leaving no orphan   *)
(*   snapshots behind (`NoOrphanSnapshots`).                               *)
(* - No own sandbox outlives its work: once its worktree is gone, its      *)
(*   owner exits, or it stops after idle timeout, the sweep removes it and *)
(*   its snapshots (`NoSandboxOutlivesWork`).                              *)
(***************************************************************************)
EXTENDS FiniteSets

CONSTANTS
    OwnBoxes,       \* own-prefix sandboxes (`fxs-<host8>-*`)
    OtherBoxes,     \* foreign sandboxes (`fxs-<other>-*`, `fxa-*`, `fxc-base-*`)
    Bug             \* "none", or one planted mutation

ASSUME OwnBoxes \cap OtherBoxes = {}
ASSUME Bug \in {
    "none",
    "sweep_removes_live_worktree",
    "remove_other_prefix",
    "remove_leaves_snapshots",
    "remove_busy"
}

Boxes == OwnBoxes \cup OtherBoxes

VARIABLES
    status,             \* [Boxes -> {"running", "stopped", "removed"}]
    snapshot,           \* [Boxes -> BOOLEAN]: sandbox has an associated snapshot
    worktreeLive,       \* [OwnBoxes -> BOOLEAN]: local worktree directory exists
    ownerLive,          \* [OwnBoxes -> BOOLEAN]: owner fx process is alive (or "shell")
    busy,               \* [OwnBoxes -> BOOLEAN]: command holds state/<key>/lock
    localKnown,         \* [OwnBoxes -> BOOLEAN]: local state/<key>/box.json exists
    removedLiveBySweep, \* ghost: sweep/--gone removed a live worktree's running sandbox
    removedOtherPrefix, \* ghost: any sweep/remove touched a box in OtherBoxes
    removedBusy         \* ghost: any sweep/remove deleted a box while busy

vars == <<status, snapshot, worktreeLive, ownerLive, busy, localKnown,
          removedLiveBySweep, removedOtherPrefix, removedBusy>>

Init ==
    /\ status = [b \in Boxes |-> "running"]
    /\ snapshot = [b \in Boxes |-> TRUE]
    /\ worktreeLive = [b \in OwnBoxes |-> TRUE]
    /\ ownerLive = [b \in OwnBoxes |-> TRUE]
    /\ busy = [b \in OwnBoxes |-> FALSE]
    /\ localKnown = [b \in OwnBoxes |-> TRUE]
    /\ removedLiveBySweep = FALSE
    /\ removedOtherPrefix = FALSE
    /\ removedBusy = FALSE

SweepEligible(b) ==
    /\ b \in OwnBoxes
    /\ status[b] # "removed"
    /\ (~busy[b] \/ Bug = "remove_busy")
    /\ IF Bug = "sweep_removes_live_worktree"
         THEN TRUE
       ELSE IF localKnown[b]
         THEN ~worktreeLive[b] \/ ~ownerLive[b] \/ status[b] = "stopped"
       ELSE status[b] = "stopped"

DeleteBox(b, isSweep) ==
    /\ status' = [status EXCEPT ![b] = "removed"]
    /\ snapshot' = [snapshot EXCEPT ![b] = IF Bug = "remove_leaves_snapshots" THEN @ ELSE FALSE]
    /\ localKnown' = IF b \in OwnBoxes THEN [localKnown EXCEPT ![b] = FALSE] ELSE localKnown
    /\ removedOtherPrefix' = (removedOtherPrefix \/ (b \in OtherBoxes))
    /\ removedLiveBySweep' = (removedLiveBySweep \/ (isSweep /\ b \in OwnBoxes /\ status[b] = "running" /\ worktreeLive[b] /\ ownerLive[b]))
    /\ removedBusy' = (removedBusy \/ (b \in OwnBoxes /\ busy[b]))
    /\ UNCHANGED <<worktreeLive, ownerLive, busy>>

StartCommand(b) ==
    /\ b \in OwnBoxes
    /\ status[b] = "running"
    /\ worktreeLive[b]
    /\ ownerLive[b]
    /\ ~busy[b]
    /\ busy' = [busy EXCEPT ![b] = TRUE]
    /\ UNCHANGED <<status, snapshot, worktreeLive, ownerLive, localKnown,
                   removedLiveBySweep, removedOtherPrefix, removedBusy>>

EndCommand(b) ==
    /\ b \in OwnBoxes
    /\ busy[b]
    /\ busy' = [busy EXCEPT ![b] = FALSE]
    /\ UNCHANGED <<status, snapshot, worktreeLive, ownerLive, localKnown,
                   removedLiveBySweep, removedOtherPrefix, removedBusy>>

DeleteWorktree(b) ==
    /\ b \in OwnBoxes
    /\ worktreeLive[b]
    /\ ~busy[b]
    /\ worktreeLive' = [worktreeLive EXCEPT ![b] = FALSE]
    /\ UNCHANGED <<status, snapshot, ownerLive, busy, localKnown,
                   removedLiveBySweep, removedOtherPrefix, removedBusy>>

OwnerExits(b) ==
    /\ b \in OwnBoxes
    /\ ownerLive[b]
    /\ ~busy[b]
    /\ ownerLive' = [ownerLive EXCEPT ![b] = FALSE]
    /\ UNCHANGED <<status, snapshot, worktreeLive, busy, localKnown,
                   removedLiveBySweep, removedOtherPrefix, removedBusy>>

LoseLocalRecord(b) ==
    /\ b \in OwnBoxes
    /\ localKnown[b]
    /\ ~busy[b]
    /\ localKnown' = [localKnown EXCEPT ![b] = FALSE]
    /\ UNCHANGED <<status, snapshot, worktreeLive, ownerLive, busy,
                   removedLiveBySweep, removedOtherPrefix, removedBusy>>

\* Non-persistent sandbox stops after its 30-to-60 minute idle timeout.
TimeoutStop(b) ==
    /\ b \in OwnBoxes
    /\ status[b] = "running"
    /\ ~busy[b]
    /\ status' = [status EXCEPT ![b] = "stopped"]
    /\ UNCHANGED <<snapshot, worktreeLive, ownerLive, busy, localKnown,
                   removedLiveBySweep, removedOtherPrefix, removedBusy>>

\* Automatic pre-create sweep or `fx sandbox remove --gone`.
SweepOne(b) ==
    IF b \in OwnBoxes
      THEN /\ SweepEligible(b)
           /\ DeleteBox(b, TRUE)
      ELSE /\ Bug = "remove_other_prefix"
           /\ status[b] # "removed"
           /\ DeleteBox(b, TRUE)

\* Explicit `fx sandbox remove [<name>...] [--all]`.
RemoveExplicit(b) ==
    IF b \in OwnBoxes
      THEN /\ status[b] # "removed"
           /\ (~busy[b] \/ Bug = "remove_busy")
           /\ DeleteBox(b, FALSE)
      ELSE /\ Bug = "remove_other_prefix"
           /\ status[b] # "removed"
           /\ DeleteBox(b, FALSE)

AllOwnRemoved == \A b \in OwnBoxes : status[b] = "removed"

Next ==
    \/ \E b \in OwnBoxes :
        \/ StartCommand(b)
        \/ EndCommand(b)
        \/ DeleteWorktree(b)
        \/ OwnerExits(b)
        \/ LoseLocalRecord(b)
        \/ TimeoutStop(b)
    \/ \E b \in Boxes :
        \/ SweepOne(b)
        \/ RemoveExplicit(b)
    \/ (AllOwnRemoved /\ UNCHANGED vars)

Fairness ==
    \A b \in OwnBoxes :
        /\ WF_vars(EndCommand(b))
        /\ WF_vars(TimeoutStop(b))
        /\ WF_vars(SweepOne(b))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Invariants and liveness.                                                *)

TypeOK ==
    /\ status \in [Boxes -> {"running", "stopped", "removed"}]
    /\ snapshot \in [Boxes -> BOOLEAN]
    /\ worktreeLive \in [OwnBoxes -> BOOLEAN]
    /\ ownerLive \in [OwnBoxes -> BOOLEAN]
    /\ busy \in [OwnBoxes -> BOOLEAN]
    /\ localKnown \in [OwnBoxes -> BOOLEAN]
    /\ removedLiveBySweep \in BOOLEAN
    /\ removedOtherPrefix \in BOOLEAN
    /\ removedBusy \in BOOLEAN

OnlyOwnPrefixRemoved ==
    /\ ~removedOtherPrefix
    /\ \A b \in OtherBoxes : status[b] # "removed"

LiveWorktreeProtected == ~removedLiveBySweep

BusyProtected == ~removedBusy

NoOrphanSnapshots ==
    \A b \in OwnBoxes : status[b] = "removed" => ~snapshot[b]

NoSandboxOutlivesWork ==
    \A b \in OwnBoxes :
        (~worktreeLive[b] \/ ~ownerLive[b] \/ status[b] = "stopped")
            ~> (status[b] = "removed" /\ ~snapshot[b])

=============================================================================
