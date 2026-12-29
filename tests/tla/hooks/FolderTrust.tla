---------------------------- MODULE FolderTrust ----------------------------
(* The code for hooks v2 is not landed yet. This model is written before the
   code, from its spec.

   Trust for each hook, by file, id, and hash. Two actors touch it: the person
   trusts or untrusts hooks and the folder, and a repo writer (a git pull, an
   editor, or the agent) changes hook files. A surface is the TUI, fx ask, ACP,
   or a subagent; it loads hooks and starts one when its event fires.

   The code it will follow, cited by path and name:
     src/core/hooks_host/trust.zig, state
       a hook runs only while its (path, id, sha256) is approved; a never
       approved id is new (it does not run and does not block); an approved id
       with a different hash is changed (it does not run and blocks its
       action); an approved hook gone from its file gets one session notice
     src/core/hooks_host/trust.zig, review and apply
       the trust step lists each hook with its hash and approves those exact
       hashes; a hook that changed since the review refuses the step
     src/core/hooks_host/runner.zig, the gate directly before the start
       right before a hook starts, fx reads the hook file and the trust file
       again and checks the approval of the exact hook it starts; a hook whose
       file changed after the load does not start
     src/core/cli/cli_ask.zig, src/acp/server.zig, src/main.zig, and the
       subagent runtime all reach hooks through the same Runtime.dispatch, so
       no surface has its own rule

   Hook identities: "repo" is id guard in .fx/hooks.json, and "person" is id
   lint in the profile hook file. Each identity stands for one (path, id);
   its hash version is the sha256 of the hook's keys. A version stands for a
   sha256; each Edit makes a new version. A version of None means absent.

   Actions: Edit (the repo writer changes a hook's hash, removes a hook, or
   adds a new unapproved hook), Review and Apply (the person's trust step, as
   two steps so a hook can change between them), Untrust, Load (a surface
   loads or refreshes its snapshot), Start (a surface starts the hook it
   loaded, after the check directly before the start), Pass (the hook does
   not run and the action goes ahead), and Block (the hook changed, so the
   action is blocked).

   Modelling choices:
   - One hook id per hook file (path".fx/hooks.json" and "~/.fx/hooks.json");
     a new hook is an id with no approval, a changed hook is an approved id
     whose hash differs, a gone hook is an approved id removed from its file.
   - A repo hook also needs the folder's trust (rule 18 keeps folder trust).
   - The scripts a hook runs are not modelled: trust covers the hook, not the
     script text.
   - Notices ("once in each session") are not modelled; a gone hook does not
     run and does not block its action.
   - Nothing else changes the trust file: fx's own agent cannot trust hooks.

   Constants select the design or a planted defect:
     MaxEdits         edits per hook
     Surfaces         the surfaces: TUI, fx ask, ACP, subagents (model values)
     SkipSurface      a surface that starts hooks with no check at all, or a
                      model value outside Surfaces (the design)
     CheckBeforeRun   TRUE: the check right before each start; FALSE: the
                      decision of the last load only
     CompareSnapshot  TRUE: the check right before a start also requires the
                      snapshot's version to be the file's version now
     ChangedDenies    TRUE: a changed hook blocks its action; FALSE lets the
                      action go ahead as if it waited
     NewRuns          FALSE: a new hook does not run; TRUE lets it start (defect)
     NewBlocks        FALSE: a new hook does not block; TRUE makes it block (defect) *)
EXTENDS Naturals, TLC

CONSTANTS MaxEdits, Surfaces, SkipSurface, CheckBeforeRun, CompareSnapshot,
          ChangedDenies, NewRuns, NewBlocks

Hooks == {"repo", "person"}
None == MaxEdits + 1
Versions == 0..MaxEdits
States == {"runs", "waits", "changed"}

VARIABLES present,     \* each hook is in its file
          ver,         \* each hook's hash version on disk
          folder,      \* the trust file says the person trusted this folder
          approved,    \* each hook's approved hash version, or None
          listed,      \* the versions the person's last review listed, or None
          snapVer,     \* each surface's snapshot: the version it read, or None
          snapState,   \* that version's state when the snapshot read it
          ranUntrusted, \* a repo hook started while the folder was not trusted
          ranNew,      \* a hook that was never approved started
          ranChanged,  \* a hook whose approved hash changed started
          badStart,    \* a start had no valid check of the exact same hash
          passedChanged, \* an action went ahead while its changed hook blocked it
          blockedByNew \* a new hook blocked the action it guards

vars == <<present, ver, folder, approved, listed, snapVer, snapState,
          ranUntrusted, ranNew, ranChanged, badStart, passedChanged, blockedByNew>>

TypeOK ==
    /\ present \in [Hooks -> BOOLEAN]
    /\ ver \in [Hooks -> Versions]
    /\ folder \in BOOLEAN
    /\ approved \in [Hooks -> Versions \cup {None}]
    /\ listed \in [Hooks -> Versions \cup {None}]
    /\ snapVer \in [Surfaces -> [Hooks -> Versions \cup {None}]]
    /\ snapState \in [Surfaces -> [Hooks -> States]]
    /\ ranUntrusted \in BOOLEAN
    /\ ranNew \in BOOLEAN
    /\ ranChanged \in BOOLEAN
    /\ badStart \in BOOLEAN
    /\ passedChanged \in BOOLEAN
    /\ blockedByNew \in BOOLEAN

\* A new hook: its id is in the file and it was never approved.
IsNewNow(h) == present[h] /\ approved[h] = None

\* trust.decideHook on the current files: new, changed, runs, waits, gone.
DecideNow(h) ==
    IF ~present[h]
      THEN (IF approved[h] # None THEN "gone" ELSE "absent")
    ELSE IF h = "repo" /\ ~folder THEN "waits"
    ELSE IF approved[h] = None THEN "waits"
    ELSE IF approved[h] = ver[h] THEN "runs"
    ELSE "changed"

Init ==
    /\ present = [h \in Hooks |-> TRUE]
    /\ ver = [h \in Hooks |-> 0]
    /\ folder = FALSE
    /\ approved = [h \in Hooks |-> None]
    /\ listed = [h \in Hooks |-> None]
    /\ snapVer = [s \in Surfaces |-> [h \in Hooks |-> None]]
    /\ snapState = [s \in Surfaces |-> [h \in Hooks |-> "waits"]]
    /\ ranUntrusted = FALSE
    /\ ranNew = FALSE
    /\ ranChanged = FALSE
    /\ badStart = FALSE
    /\ passedChanged = FALSE
    /\ blockedByNew = FALSE

\* The repo writer or editor changes one hook file: a new hash, a removal, or
\* a new unapproved hook that appears.
Edit(h) ==
    /\ ( \/
           /\ present[h] /\ ver[h] < MaxEdits
           /\ present' = present
           /\ ver' = [ver EXCEPT ![h] = @ + 1]
         \/
           /\ present[h]
           /\ present' = [present EXCEPT ![h] = FALSE]
           /\ ver' = ver
         \/
           /\ ~present[h] /\ approved[h] = None
           /\ present' = [present EXCEPT ![h] = TRUE]
           /\ ver' = ver )
    /\ UNCHANGED <<folder, approved, listed, snapVer, snapState, ranUntrusted,
                   ranNew, ranChanged, badStart, passedChanged, blockedByNew>>

\* trust.review: the person reads each present hook and its hash.
Review ==
    /\ listed' = [h \in Hooks |-> IF present[h] THEN ver[h] ELSE None]
    /\ UNCHANGED <<present, ver, folder, approved, snapVer, snapState,
                   ranUntrusted, ranNew, ranChanged, badStart, passedChanged,
                   blockedByNew>>

ReviewUnchanged ==
    \A h \in Hooks : listed[h] # None => (present[h] /\ ver[h] = listed[h])

\* trust.apply: under the lock, each listed hook is read again; any hook that
\* changed since the review refuses the whole step. Approving a hook also
\* trusts the folder.
Apply ==
    /\ \E h \in Hooks : listed[h] # None
    /\ IF ReviewUnchanged
         THEN ( /\ folder' = TRUE
                /\ approved' = [h \in Hooks |->
                      IF listed[h] # None THEN listed[h] ELSE approved[h]] )
         ELSE UNCHANGED <<folder, approved>>
    /\ listed' = [h \in Hooks |-> None]
    /\ UNCHANGED <<present, ver, snapVer, snapState, ranUntrusted, ranNew,
                   ranChanged, badStart, passedChanged, blockedByNew>>

\* untrust: the folder and its repo hooks lose their approval; the person's
\* own hook keeps its approval.
Untrust ==
    /\ folder' = FALSE
    /\ approved' = [approved EXCEPT !["repo"] = None]
    /\ UNCHANGED <<present, ver, listed, snapVer, snapState, ranUntrusted,
                   ranNew, ranChanged, badStart, passedChanged, blockedByNew>>

\* loader.load: at a surface's start and at each turn's refresh.
Load(s) ==
    /\ snapVer' = [snapVer EXCEPT ![s] =
          [h \in Hooks |-> IF present[h] THEN ver[h] ELSE None]]
    /\ snapState' = [snapState EXCEPT ![s] =
          [h \in Hooks |-> IF present[h] THEN DecideNow(h) ELSE "waits"]]
    /\ UNCHANGED <<present, ver, folder, approved, listed, ranUntrusted,
                   ranNew, ranChanged, badStart, passedChanged, blockedByNew>>

\* The check directly before a start: reads the hook file and trust file now,
\* and requires the exact snapshot hook to still be the approved hash.
GateNow(s, h) ==
    IF ~present[h]
      THEN (IF approved[h] # None THEN "gone" ELSE "absent")
    ELSE IF h = "repo" /\ ~folder THEN "waits"
    ELSE IF approved[h] = None THEN "waits"
    ELSE IF approved[h] # ver[h] THEN "changed"
    ELSE IF CompareSnapshot /\ (snapVer[s][h] # ver[h]) THEN "changed"
    ELSE "runs"

CheckNow(s, h) == GateNow(s, h) = "runs"

\* The state the hook has when its event fires: from the check right before
\* the start, or, with the check only at load, from the load.
GateAtEvent(s, h) == IF CheckBeforeRun THEN GateNow(s, h) ELSE snapState[s][h]

\* The hook changed since the person approved it (or the snapshot is stale).
\* A hook that disappeared from its file only gets a notice and does not block.
ChangedNow(s, h) ==
    /\ approved[h] # None
    /\ present[h]
    /\ (approved[h] # ver[h]
        \/ (snapVer[s][h] # None /\ ver[h] # snapVer[s][h]))

\* A surface starts the hook from its snapshot, after the check.
Start(s, h) ==
    /\ snapVer[s][h] # None
    /\ ( \/ s = SkipSurface
         \/ GateAtEvent(s, h) = "runs"
         \/ NewRuns /\ GateAtEvent(s, h) = "waits" /\ IsNewNow(h) )
    /\ ranUntrusted' = (ranUntrusted \/ (h = "repo" /\ ~folder))
    /\ ranNew' = (ranNew \/ (approved[h] = None))
    /\ ranChanged' = (ranChanged \/
          (approved[h] # None
           /\ (~present[h] \/ approved[h] # snapVer[s][h]
               \/ ver[h] # snapVer[s][h])))
    /\ badStart' = (badStart \/
          ~(present[h]
            /\ (h # "repo" \/ folder)
            /\ approved[h] # None
            /\ approved[h] = snapVer[s][h]
            /\ ver[h] = snapVer[s][h]))
    /\ UNCHANGED <<present, ver, folder, approved, listed, snapVer, snapState,
                   passedChanged, blockedByNew>>

\* The event fires and the hook does not run; the action it guards goes ahead.
\* A new hook waits and does not block. A changed hook passes only in the
\* planted defect.
Pass(s, h) ==
    /\ snapVer[s][h] # None
    /\ s # SkipSurface
    /\ ( \/ (GateAtEvent(s, h) = "waits"
             /\ ~(NewBlocks /\ IsNewNow(h)))
         \/ GateAtEvent(s, h) = "gone"
         \/ (GateAtEvent(s, h) = "changed" /\ ~ChangedDenies) )
    /\ passedChanged' = (passedChanged
          \/ (GateAtEvent(s, h) = "changed")
          \/ ChangedNow(s, h))
    /\ UNCHANGED <<present, ver, folder, approved, listed, snapVer, snapState,
                   ranUntrusted, ranNew, ranChanged, badStart, blockedByNew>>

\* The event fires and the changed hook blocks the action. In the planted
\* defect, a new hook blocks too.
Block(s, h) ==
    /\ snapVer[s][h] # None
    /\ s # SkipSurface
    /\ ( \/ GateAtEvent(s, h) = "changed"
         \/ NewBlocks /\ GateAtEvent(s, h) = "waits" /\ IsNewNow(h) )
    /\ blockedByNew' = (blockedByNew
          \/ (NewBlocks /\ GateAtEvent(s, h) = "waits" /\ IsNewNow(h)))
    /\ UNCHANGED <<present, ver, folder, approved, listed, snapVer, snapState,
                   ranUntrusted, ranNew, ranChanged, badStart, passedChanged>>

Next ==
    \/ \E h \in Hooks : Edit(h)
    \/ Review
    \/ Apply
    \/ Untrust
    \/ \E s \in Surfaces : Load(s)
    \/ \E s \in Surfaces, h \in Hooks : Start(s, h)
    \/ \E s \in Surfaces, h \in Hooks : Pass(s, h)
    \/ \E s \in Surfaces, h \in Hooks : Block(s, h)

Spec == Init /\ [][Next]_vars

\* The surfaces follow one rule, so any order of them is the same model (the design's configs only).
SurfaceSymmetry == Permutations(Surfaces)

\* F1: a hook from repo content runs only in a folder the person trusted, on every surface.
NoRepoHookInUntrustedFolder == ~ranUntrusted

\* Rule 9: a hook that was never approved does not run.
NoNewHookRuns == ~ranNew

\* Rule 9: an untrusted new hook does not block the action it guards.
NewHookDoesNotBlock == ~blockedByNew

\* Rule 10: a hook whose approved hash changed blocks its action.
ChangedHookBlocks == ~passedChanged /\ ~ranChanged

\* Rule 12: fx checks the approval of the exact hook it starts, directly
\* before the start, and starts only the exact hash it checked.
TrustCheckBeforeStart == ~badStart

=============================================================================
