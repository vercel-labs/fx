---------------------------- MODULE FolderTrust ----------------------------
(* Folder trust for user hooks: which hooks may start, with three actors. The
   person trusts or untrusts the folder; a repo writer (a git pull, an editor,
   the agent's own edits) changes hook files; fx loads the hooks on each
   surface and starts them.

   The code it follows, cited by path and name:
     src/core/hooks_host/trust.zig, decide
       a repo file's hooks need the folder's trust, and every file's hooks run
       only while the hash the person approved is the hash of its hooks now
     src/core/hooks_host/folder_trust.zig, review and apply
       the trust step lists each file that does not run and records the folder
       and each listed file's hash; apply reads each file again under the trust
       file's lock and refuses the step when one changed since the review
     src/core/hooks_host/folder_trust.zig, untrust
       forgets the folder and the approvals of its repo files
     src/core/hooks_host/loader.zig, load and Snapshot.runnable
       each load (at start and at each turn's refresh) decides each file once;
       a run that needs trust takes only the files that run, and a refused or
       newer-version trust file runs nothing; a version 1 trust file loads empty
       (non-blocking migration) and is backed up to hooks-trust.json.v1.bak on
       upgrade to version 2
     src/core/hooks_host/loader.zig, checkBeforeRun (and stateNow), and
       src/core/hooks_host/runtime.zig, RunHost.hookGate
       right before a hook starts, fx re-hashes its file and reloads the trust
       file once; the hook starts only when the file's hooks are still the
       snapshot's, the hook is not disabled, and decide says they run. A trust
       file read error fails closed to changed for any source that was not
       already waiting; a disabled hook returns waits immediately
     src/core/cli/cli_ask.zig, src/acp/server.zig, src/main.zig, and the
       subagent runtime all reach hooks through the same Runtime.dispatch, so
       no surface has its own rule

   Actions: Edit (the repo writer changes one file's hooks), Review and Apply
   (the person's trust step, as two steps so a file can change between them),
   Untrust, CorruptTrust (the trust file becomes unreadable, corrupt, or
   refused), ToggleDisable (the person disables or re-enables a hook in the
   trust file), Load (a surface loads or refreshes its snapshot), Start (a surface starts one file's hook from its snapshot), and
   Pass (the action a loaded hook guards goes ahead without that hook's answer).

   Modelling choices:
   - Two hook files: "repo" (.fx/hooks.json) and "person" (the profile
     file, with its hooks for each workspace). A file's state is a
     version number; each Edit makes a new version, and a version stands for
     the hash of the file's hooks.
   - The trust file holds the folder flag and, per file, the version the person
     approved (None when there is none).
   - A snapshot holds, per file, the version it read and that version's state
     when it was read: runs, waits for trust, or changed (approved before, its
     hooks differ now). A hook starts with the snapshot's version: that is the
     command the process runs. A hook that waits at load is left out of the
     run (Snapshot.runnable), so the model has no Pass for it.
   - Trust schema versions: "v1" loads empty (non-blocking migration) and
     upgrades to "v2" on Apply while recording a .v1.bak backup once; "v2" is
     current; "newer" (version > 2) is read-only and runs nothing.
   - The scripts a hook runs are not modelled: the folder's trust covers them.
   - Nothing else changes the trust file: AI_AGENT=fx (trust.refusedForAgent)
     is a cooperative seatbelt against accidental self-trust (not a hard
     security boundary, since an untrusted process could unset AI_AGENT), and
     fx's own file tools refuse the trust file.

   Constants select the design or a planted defect:
     MaxEdits          edits per file
     Surfaces          the surfaces: TUI, fx ask, ACP, subagents (model values)
     SkipSurface       a surface that starts hooks with no check at all, or a
                       model value outside Surfaces (the design)
     CheckBeforeRun    TRUE: the check right before each start (RunHost.hookGate
                       calling loader.checkBeforeRun);
                       FALSE: the decision of the last load only
     CompareSnapshot   TRUE: the check right before a start also requires the
                       snapshot's version to be the file's version now
     ChangedDenies     TRUE: a hook whose approved file changed denies the action
                       it guards (merge.zig, the .changed arm); FALSE treats it
                       as a hook that waits, so the action goes ahead
     FailClosedReload  TRUE: a corrupt/refused trust file during checkBeforeRun
                       returns changed for any previously-runnable or changed
                       source; FALSE downgrades it to waits
     CheckDisabled     TRUE: checkBeforeRun returns waits immediately when a
                       hook is disabled on disk; FALSE ignores the disabled flag
     RefuseNewerWrite  TRUE: Apply and Untrust refuse a schema version newer
                       than 2 without writing; FALSE lets them overwrite it *)
EXTENDS Naturals, TLC

CONSTANTS MaxEdits, Surfaces, SkipSurface, CheckBeforeRun, CompareSnapshot,
          ChangedDenies, FailClosedReload, CheckDisabled, RefuseNewerWrite

Files == {"repo", "person"}
None == MaxEdits + 1
Versions == 0..MaxEdits
Schemas == {"v1", "v2", "newer"}
Owner(f) == IF f = "repo" THEN "repo" ELSE "person"

VARIABLES ver,            \* each file's version on disk
          folder,         \* the trust file says the person trusted this folder
          approved,       \* the version of each file the trust file approves, or None
          listed,         \* the versions the person's last review listed, or None
          schema,         \* trust file schema version: v1, v2, or newer (> 2)
          trustReadable,  \* TRUE when hooks-trust.json can be loaded cleanly
          disabled,       \* per-file hook disabled flag recorded in hooks-trust.json
          snap,           \* each surface's snapshot: the version it read of each file, or None
          snapState,      \* that version's state when the snapshot read it
          ranUntrusted,   \* a repo hook started while the folder was not trusted
          ranUnapproved,  \* a hook started from a version the person did not approve
          ranDisabled,    \* a disabled hook started
          ranUnsafeTrust, \* a hook started while trust was unreadable or not v2
          wroteNewer,     \* Apply or Untrust overwrote a newer-version trust file
          passedChanged   \* an action went ahead without its guard while the guard's approved file had changed

trustVars == <<schema, trustReadable, disabled>>
flagVars == <<ranUntrusted, ranUnapproved, ranDisabled, ranUnsafeTrust, wroteNewer, passedChanged>>
vars == <<ver, folder, approved, listed, trustVars, snap, snapState, flagVars>>

States == {"runs", "waits", "changed"}

TypeOK ==
    /\ ver \in [Files -> Versions]
    /\ folder \in BOOLEAN
    /\ approved \in [Files -> Versions \cup {None}]
    /\ listed \in [Files -> Versions \cup {None}]
    /\ schema \in Schemas
    /\ trustReadable \in BOOLEAN
    /\ disabled \in [Files -> BOOLEAN]
    /\ snap \in [Surfaces -> [Files -> Versions \cup {None}]]
    /\ snapState \in [Surfaces -> [Files -> States]]
    /\ ranUntrusted \in BOOLEAN
    /\ ranUnapproved \in BOOLEAN
    /\ ranDisabled \in BOOLEAN
    /\ ranUnsafeTrust \in BOOLEAN
    /\ wroteNewer \in BOOLEAN
    /\ passedChanged \in BOOLEAN

\* trust.decide: whether version v of file f runs with the trust file as it is.
\* A v1 or newer-version store loads empty (v1 awaits re-trust; newer is read-only).
Runs(f, v) == trustReadable /\ schema = "v2" /\ (Owner(f) = "repo" => folder) /\ approved[f] = v

\* trust.decide in full: runs, waits for trust, or changed.
Decide(f, v) ==
    IF ~trustReadable \/ schema # "v2" THEN "waits"
    ELSE IF Runs(f, v) THEN "runs"
    ELSE IF (Owner(f) = "repo" => folder) /\ approved[f] # None THEN "changed"
    ELSE "waits"

\* The guard must fail closed: either the trust file is unreadable for a previously
\* active/changed source, or the person approved file f (still enabled) and the
\* hooks surface s would run from it are not the approved ones now.
ChangedNow(s, f) ==
    \/ /\ ~trustReadable
       /\ snapState[s][f] # "waits"
    \/ /\ trustReadable
       /\ ~disabled[f]
       /\ schema = "v2"
       /\ (Owner(f) = "repo" => folder)
       /\ approved[f] # None
       /\ (approved[f] # ver[f] \/ ver[f] # snap[s][f])

Init ==
    /\ ver = [f \in Files |-> 0]
    /\ folder = FALSE
    /\ approved = [f \in Files |-> None]
    /\ listed = [f \in Files |-> None]
    /\ schema \in Schemas
    /\ trustReadable = TRUE
    /\ disabled = [f \in Files |-> FALSE]
    /\ snap = [s \in Surfaces |-> [f \in Files |-> None]]
    /\ snapState = [s \in Surfaces |-> [f \in Files |-> "waits"]]
    /\ ranUntrusted = FALSE
    /\ ranUnapproved = FALSE
    /\ ranDisabled = FALSE
    /\ ranUnsafeTrust = FALSE
    /\ wroteNewer = FALSE
    /\ passedChanged = FALSE

\* The repo writer, or an editor, changes the hooks of one file.
Edit(f) ==
    /\ ver[f] < MaxEdits
    /\ ver' = [ver EXCEPT ![f] = @ + 1]
    /\ UNCHANGED <<folder, approved, listed, trustVars, snap, snapState, flagVars>>

\* folder_trust.review: the person reads the list of each file as it is now.
Review ==
    /\ listed' = ver
    /\ UNCHANGED <<ver, folder, approved, trustVars, snap, snapState, flagVars>>

\* folder_trust.apply: under the lock, each listed file is read again; a file that
\* changed since the review refuses the whole step (HooksChanged). Upgrading from
\* v1 backs up the file once to .v1.bak and writes v2; newer schemas stay read-only.
Apply ==
    /\ \A f \in Files : listed[f] # None
    /\ trustReadable
    /\ IF schema = "newer"
       THEN /\ wroteNewer' = (wroteNewer \/ ~RefuseNewerWrite)
            /\ UNCHANGED <<folder, approved, schema>>
       ELSE IF listed = ver
       THEN /\ folder' = TRUE
            /\ approved' = listed
            /\ schema' = "v2"
            /\ UNCHANGED wroteNewer
       ELSE UNCHANGED <<folder, approved, schema, wroteNewer>>
    /\ listed' = [f \in Files |-> None]
    /\ UNCHANGED <<ver, trustReadable, disabled, snap, snapState,
                   ranUntrusted, ranUnapproved, ranDisabled, ranUnsafeTrust, passedChanged>>

\* folder_trust.untrust: the folder and its repo files' approvals go; the person's
\* own file keeps its approval. Refused on unreadable or newer-version trust files.
Untrust ==
    /\ trustReadable
    /\ IF schema = "newer"
       THEN /\ ~RefuseNewerWrite
            /\ wroteNewer' = TRUE
            /\ UNCHANGED <<folder, approved>>
       ELSE /\ schema = "v2"
            /\ folder' = FALSE
            /\ approved' = [approved EXCEPT !["repo"] = None]
            /\ UNCHANGED wroteNewer
    /\ UNCHANGED <<ver, listed, trustVars, snap, snapState,
                   ranUntrusted, ranUnapproved, ranDisabled, ranUnsafeTrust, passedChanged>>

\* The trust file becomes corrupt, symlinked, or group/world-writable (refused on load).
CorruptTrust ==
    /\ trustReadable
    /\ trustReadable' = FALSE
    /\ UNCHANGED <<ver, folder, approved, listed, schema, disabled, snap, snapState, flagVars>>

\* The person disables or re-enables a hook in a v2 trust file.
ToggleDisable(f) ==
    /\ trustReadable
    /\ schema = "v2"
    /\ disabled' = [disabled EXCEPT ![f] = ~@]
    /\ UNCHANGED <<ver, folder, approved, listed, schema, trustReadable, snap, snapState, flagVars>>

\* loader.load: at a surface's start and at each turn's refresh.
\* Snapshot.runnable omits waiting, disabled, refused, and newer-version hooks,
\* so non-skipped surfaces do not retain a version for them.
Load(s) ==
    /\ LET st == [f \in Files |-> IF disabled[f] THEN "waits" ELSE Decide(f, ver[f])]
       IN /\ snap' = [snap EXCEPT ![s] =
                [f \in Files |-> IF s = SkipSurface \/ st[f] # "waits" THEN ver[f] ELSE None]]
          /\ snapState' = [snapState EXCEPT ![s] = st]
    /\ UNCHANGED <<ver, folder, approved, listed, trustVars, flagVars>>

\* loader.checkBeforeRun (fileStateNow): the single trust-load check right before a hook starts.
GateNow(s, f) ==
    IF CompareSnapshot /\ ver[f] # snap[s][f] THEN "changed"
    ELSE IF ~trustReadable THEN
        IF FailClosedReload /\ snapState[s][f] # "waits" THEN "changed" ELSE "waits"
    ELSE IF CheckDisabled /\ disabled[f] THEN "waits"
    ELSE Decide(f, ver[f])

CheckNow(s, f) == GateNow(s, f) = "runs"

\* The state the hook has when its event fires: from the check right before the start, or, with the check only at
\* load, from the load.
GateAtEvent(s, f) == IF CheckBeforeRun THEN GateNow(s, f) ELSE snapState[s][f]

\* Runtime.dispatch through RunHost.hookGate: surface s starts file f's hook from its snapshot.
Start(s, f) ==
    /\ snap[s][f] # None
    /\ s = SkipSurface \/ snapState[s][f] = "runs"
    /\ s = SkipSurface \/ ~CheckBeforeRun \/ CheckNow(s, f)
    /\ ranUntrusted' = (ranUntrusted \/ (Owner(f) = "repo" /\ ~folder))
    /\ ranUnapproved' = (ranUnapproved \/ approved[f] # snap[s][f])
    /\ ranDisabled' = (ranDisabled \/ disabled[f])
    /\ ranUnsafeTrust' = (ranUnsafeTrust \/ ~trustReadable \/ schema # "v2")
    /\ UNCHANGED <<ver, folder, approved, listed, trustVars, snap, snapState, wroteNewer, passedChanged>>

\* Runtime.dispatch: the event of a loaded hook fires, and the hook gives no answer: it waits for trust, is disabled,
\* or changed and the run does not deny. The action it guards goes ahead.
Pass(s, f) ==
    /\ snap[s][f] # None
    /\ snapState[s][f] # "waits"
    /\ s # SkipSurface
    /\ GateAtEvent(s, f) = "waits" \/ (GateAtEvent(s, f) = "changed" /\ ~ChangedDenies)
    /\ passedChanged' = (passedChanged \/ ChangedNow(s, f))
    /\ UNCHANGED <<ver, folder, approved, listed, trustVars, snap, snapState,
                   ranUntrusted, ranUnapproved, ranDisabled, ranUnsafeTrust, wroteNewer>>

Next ==
    \/ \E f \in Files : Edit(f)
    \/ Review
    \/ Apply
    \/ Untrust
    \/ CorruptTrust
    \/ \E f \in Files : ToggleDisable(f)
    \/ \E s \in Surfaces : Load(s)
    \/ \E s \in Surfaces, f \in Files : Start(s, f)
    \/ \E s \in Surfaces, f \in Files : Pass(s, f)

Spec == Init /\ [][Next]_vars

\* The surfaces follow one rule, so any order of them is the same model (the design's configs only).
SurfaceSymmetry == Permutations(Surfaces)

\* A hook from repo content runs only in a folder the person trusted, on every surface.
NoRepoHookInUntrustedFolder == ~ranUntrusted

\* A hook runs only from the hooks of a file as the person approved them.
NoHookFromChangedFile == ~ranUnapproved

\* A hook that was disabled on disk never starts.
NoDisabledHookRuns == ~ranDisabled

\* No hook starts when the trust file is unreadable/refused, v1, or newer than v2.
NoHookOnUnsafeTrust == ~ranUnsafeTrust

\* A trust file with schema version newer than 2 is never overwritten.
NewerTrustReadOnly == ~wroteNewer

\* A guard whose approved file changed (or whose trust file failed to reload) still stops the action it guards.
ChangedGuardDenies == ~passedChanged

=============================================================================
