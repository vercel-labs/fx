---------------------------- MODULE SandboxBase -----------------------------
(***************************************************************************)
(* State machine for `fx sandbox` base snapshots through the fx sandbox    *)
(* protocol (PR 9):                                                        *)
(* - Agent sets up a worktree sandbox (`fx sandbox run --no-copy ...`) and *)
(*   saves it via `fx sandbox snapshot save` (`snapshot/create` with       *)
(*   `stop: true, expiration: "0"`).                                       *)
(* - Right after save, fx removes the stopped builder sandbox without      *)
(*   `deleteOrphanSnapshots`, atomically stores `{id, host, provider,      *)
(*   project}` in `~/.fx/sandbox/config.json`, and removes the previous    *)
(*   base via `snapshot/remove` ONLY when it belongs to this host,         *)
(*   provider, and project.                                                *)
(* - Every new sandbox (`sandbox/create`) uses the saved base ONLY when    *)
(*   it belongs to this host, provider, and project.                       *)
(* - If the saved own base is gone remotely, fx refuses BEFORE any copy    *)
(*   (exit 125).                                                           *)
(* - A failed setup saves no snapshot and keeps the old base untouched.    *)
(*                                                                         *)
(* Rules checked (`RULES.md` R3.4, R4.4, R7.2):                            *)
(* - FailedSetupKeepsOldBase: failed setup never saves or alters the base. *)
(* - ReplacedOwnBaseRemoved: replacing an own base removes the old         *)
(*   snapshot and keeps the new snapshot alive.                            *)
(* - NoForeignSnapshotCreate: never creates from or deletes a snapshot     *)
(*   belonging to another host, provider, or project.                      *)
(* - GoneBaseStopsBeforeCopy: a deleted own base stops with exit 125       *)
(*   before any file copy runs.                                            *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    Bug

ASSUME Bug \in {
    "none",
    "failed_setup_saves",
    "replace_leaves_old",
    "create_foreign",
    "gone_base_no_refuse"
}

Hosts == {"h1", "h2"}
Providers == {"vercel", "other"}
Projects == {"p1", "p2"}
SnapIds == {"s1", "s2"}

NoneBase == [id |-> "none", host |-> "none", provider |-> "none", project |-> "none"]

VARIABLES
    activeHost,
    activeProvider,
    activeProject,
    configBase,          \* NoneBase or [id, host, provider, project]
    remoteSnaps,         \* SUBSET SnapIds currently existing on provider
    builderBox,          \* "none" | "running" | "stopped" | "removed"
    setupState,          \* "idle" | "ok" | "failed"
    nextSnap,            \* 1 | 2 | 3
    savedOnFailedSetup,  \* BOOLEAN
    replacedOwnOldSnap,  \* "none" | SnapIds
    usedForeignSnap,     \* BOOLEAN
    deletedForeignSnap,  \* BOOLEAN
    goneBaseNotRefused,  \* BOOLEAN
    copyUploaded,        \* BOOLEAN
    lastCreateOutcome    \* "none" | "ok_from_base" | "ok_clean" | "refused_125_gone"

vars == <<activeHost, activeProvider, activeProject, configBase, remoteSnaps,
          builderBox, setupState, nextSnap, savedOnFailedSetup,
          replacedOwnOldSnap, usedForeignSnap, deletedForeignSnap,
          goneBaseNotRefused, copyUploaded, lastCreateOutcome>>

IsOwnBase(b) ==
    /\ b.id # "none"
    /\ b.host = activeHost
    /\ b.provider = activeProvider
    /\ b.project = activeProject

SnapName(n) == IF n = 1 THEN "s1" ELSE "s2"

Init ==
    /\ activeHost = "h1"
    /\ activeProvider = "vercel"
    /\ activeProject = "p1"
    /\ configBase = NoneBase
    /\ remoteSnaps = {}
    /\ builderBox = "none"
    /\ setupState = "idle"
    /\ nextSnap = 1
    /\ savedOnFailedSetup = FALSE
    /\ replacedOwnOldSnap = "none"
    /\ usedForeignSnap = FALSE
    /\ deletedForeignSnap = FALSE
    /\ goneBaseNotRefused = FALSE
    /\ copyUploaded = FALSE
    /\ lastCreateOutcome = "none"

\* Agent starts a clean builder sandbox for setup (`fx sandbox run --no-copy --no-snapshot`).
StartBuilder ==
    /\ builderBox \in {"none", "removed"}
    /\ nextSnap <= 2
    /\ builderBox' = "running"
    /\ setupState' = "idle"
    /\ UNCHANGED <<activeHost, activeProvider, activeProject, configBase, remoteSnaps,
                   nextSnap, savedOnFailedSetup, replacedOwnOldSnap, usedForeignSnap,
                   deletedForeignSnap, goneBaseNotRefused, copyUploaded, lastCreateOutcome>>

\* Setup commands in builder succeed.
SetupSucceeds ==
    /\ builderBox = "running"
    /\ setupState = "idle"
    /\ setupState' = "ok"
    /\ UNCHANGED <<activeHost, activeProvider, activeProject, configBase, remoteSnaps,
                   builderBox, nextSnap, savedOnFailedSetup, replacedOwnOldSnap,
                   usedForeignSnap, deletedForeignSnap, goneBaseNotRefused,
                   copyUploaded, lastCreateOutcome>>

\* Setup commands in builder fail.
SetupFails ==
    /\ builderBox = "running"
    /\ setupState = "idle"
    /\ setupState' = "failed"
    /\ UNCHANGED <<activeHost, activeProvider, activeProject, configBase, remoteSnaps,
                   builderBox, nextSnap, savedOnFailedSetup, replacedOwnOldSnap,
                   usedForeignSnap, deletedForeignSnap, goneBaseNotRefused,
                   copyUploaded, lastCreateOutcome>>

\* `fx sandbox snapshot save`: snapshots builder (`stop: true, expiration: "0"`),
\* removes stopped builder with `deleteOrphanSnapshots: false`, atomically updates
\* `config.json`, and removes previous own base via `snapshot/remove`.
SaveSnapshot ==
    /\ builderBox = "running"
    /\ nextSnap <= 2
    /\ \/ setupState = "ok"
       \/ (setupState = "failed" /\ Bug = "failed_setup_saves")
    /\ LET newId == SnapName(nextSnap)
           newBase == [id |-> newId, host |-> activeHost, provider |-> activeProvider, project |-> activeProject]
           oldOwn == IsOwnBase(configBase) /\ configBase.id # newId
           afterAdd == remoteSnaps \cup {newId}
           afterRemove ==
               IF oldOwn /\ Bug # "replace_leaves_old"
                 THEN afterAdd \ {configBase.id}
                 ELSE afterAdd
       IN /\ remoteSnaps' = afterRemove
          /\ configBase' = newBase
          /\ builderBox' = "removed"
          /\ setupState' = "idle"
          /\ nextSnap' = nextSnap + 1
          /\ savedOnFailedSetup' = (savedOnFailedSetup \/ (setupState = "failed"))
          /\ replacedOwnOldSnap' = IF oldOwn THEN configBase.id ELSE replacedOwnOldSnap
          /\ UNCHANGED <<activeHost, activeProvider, activeProject, usedForeignSnap,
                         deletedForeignSnap, goneBaseNotRefused, copyUploaded, lastCreateOutcome>>

\* Failed setup aborts without calling `snapshot save`; old base stays intact.
AbortFailedSetup ==
    /\ builderBox = "running"
    /\ setupState = "failed"
    /\ builderBox' = "removed"
    /\ setupState' = "idle"
    /\ UNCHANGED <<activeHost, activeProvider, activeProject, configBase, remoteSnaps,
                   nextSnap, savedOnFailedSetup, replacedOwnOldSnap, usedForeignSnap,
                   deletedForeignSnap, goneBaseNotRefused, copyUploaded, lastCreateOutcome>>

\* External deletion on the provider (e.g. someone deleted the base snapshot in Vercel dashboard).
ExternalDeleteSnapshot ==
    /\ configBase.id \in remoteSnaps
    /\ remoteSnaps' = remoteSnaps \ {configBase.id}
    /\ UNCHANGED <<activeHost, activeProvider, activeProject, configBase, builderBox,
                   setupState, nextSnap, savedOnFailedSetup, replacedOwnOldSnap,
                   usedForeignSnap, deletedForeignSnap, goneBaseNotRefused,
                   copyUploaded, lastCreateOutcome>>

\* Switch active host, provider, or linked project (e.g. copied config.json or re-linked).
SwitchContext ==
    /\ \E h \in Hosts, p \in Providers, pr \in Projects :
         /\ <<h, p, pr>> # <<activeHost, activeProvider, activeProject>>
         /\ activeHost' = h
         /\ activeProvider' = p
         /\ activeProject' = pr
    /\ UNCHANGED <<configBase, remoteSnaps, builderBox, setupState, nextSnap,
                   savedOnFailedSetup, replacedOwnOldSnap, usedForeignSnap,
                   deletedForeignSnap, goneBaseNotRefused, copyUploaded, lastCreateOutcome>>

\* `fx sandbox run` creates a fresh worktree sandbox (`prepareFreshBox`).
CreateWorktreeBox ==
    /\ configBase.id # "none"
    /\ IF IsOwnBase(configBase)
         THEN IF configBase.id \in remoteSnaps
                THEN /\ lastCreateOutcome' = "ok_from_base"
                     /\ copyUploaded' = TRUE
                     /\ UNCHANGED <<usedForeignSnap, goneBaseNotRefused>>
                ELSE IF Bug = "gone_base_no_refuse"
                       THEN /\ lastCreateOutcome' = "ok_clean"
                            /\ copyUploaded' = TRUE
                            /\ goneBaseNotRefused' = TRUE
                            /\ UNCHANGED usedForeignSnap
                       ELSE /\ lastCreateOutcome' = "refused_125_gone"
                            /\ copyUploaded' = FALSE
                            /\ UNCHANGED <<usedForeignSnap, goneBaseNotRefused>>
         ELSE \* Saved base belongs to another host, provider, or project.
              IF Bug = "create_foreign"
                THEN /\ lastCreateOutcome' = "ok_from_base"
                     /\ copyUploaded' = TRUE
                     /\ usedForeignSnap' = TRUE
                     /\ UNCHANGED goneBaseNotRefused
                ELSE /\ lastCreateOutcome' = "ok_clean"
                     /\ copyUploaded' = TRUE
                     /\ UNCHANGED <<usedForeignSnap, goneBaseNotRefused>>
    /\ UNCHANGED <<activeHost, activeProvider, activeProject, configBase, remoteSnaps,
                   builderBox, setupState, nextSnap, savedOnFailedSetup,
                   replacedOwnOldSnap, deletedForeignSnap>>

\* `fx sandbox snapshot remove`: removes remote snapshot ONLY if own, clears config.json.
RemoveSavedSnapshot ==
    /\ configBase.id # "none"
    /\ IF IsOwnBase(configBase)
         THEN /\ remoteSnaps' = remoteSnaps \ {configBase.id}
              /\ UNCHANGED deletedForeignSnap
         ELSE /\ UNCHANGED remoteSnaps
              /\ UNCHANGED deletedForeignSnap
    /\ configBase' = NoneBase
    /\ UNCHANGED <<activeHost, activeProvider, activeProject, builderBox, setupState,
                   nextSnap, savedOnFailedSetup, replacedOwnOldSnap, usedForeignSnap,
                   goneBaseNotRefused, copyUploaded, lastCreateOutcome>>

Next ==
    \/ StartBuilder
    \/ SetupSucceeds
    \/ SetupFails
    \/ SaveSnapshot
    \/ AbortFailedSetup
    \/ ExternalDeleteSnapshot
    \/ SwitchContext
    \/ CreateWorktreeBox
    \/ RemoveSavedSnapshot

Spec == Init /\ [][Next]_vars

BaseSet ==
    {NoneBase} \cup [id : SnapIds, host : Hosts, provider : Providers, project : Projects]

TypeOK ==
    /\ activeHost \in Hosts
    /\ activeProvider \in Providers
    /\ activeProject \in Projects
    /\ configBase \in BaseSet
    /\ remoteSnaps \subseteq SnapIds
    /\ builderBox \in {"none", "running", "stopped", "removed"}
    /\ setupState \in {"idle", "ok", "failed"}
    /\ nextSnap \in {1, 2, 3}
    /\ savedOnFailedSetup \in BOOLEAN
    /\ replacedOwnOldSnap \in ({"none"} \cup SnapIds)
    /\ usedForeignSnap \in BOOLEAN
    /\ deletedForeignSnap \in BOOLEAN
    /\ goneBaseNotRefused \in BOOLEAN
    /\ copyUploaded \in BOOLEAN
    /\ lastCreateOutcome \in {"none", "ok_from_base", "ok_clean", "refused_125_gone"}

FailedSetupKeepsOldBase ==
    ~savedOnFailedSetup

ReplacedOwnBaseRemoved ==
    replacedOwnOldSnap = "none" \/ replacedOwnOldSnap \notin remoteSnaps

NoForeignSnapshotCreate ==
    ~usedForeignSnap /\ ~deletedForeignSnap

GoneBaseStopsBeforeCopy ==
    /\ ~goneBaseNotRefused
    /\ (lastCreateOutcome = "refused_125_gone" => ~copyUploaded)

=============================================================================
