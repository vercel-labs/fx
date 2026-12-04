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
       a run that needs trust takes only the files that run
     src/core/hooks_host/loader.zig, stateNow, and runtime.zig, HoldGate
       right before a hook starts, fx reads its file and the trust file again;
       the hook starts only when the file's hooks are still the snapshot's and
       decide says they run
     src/core/cli/cli_ask.zig, src/acp/server.zig, src/main.zig, and the
       subagent runtime all reach hooks through the same Runtime.dispatch, so
       no surface has its own rule

   Actions: Edit (the repo writer changes one file's hooks), Review and Apply
   (the person's trust step, as two steps so a file can change between them),
   Untrust, Load (a surface loads or refreshes its snapshot), and Start (a
   surface starts one file's hook from its snapshot).

   Modelling choices:
   - Two hook files: "repo" (.fx/hooks.json, .claude/settings.json) and
     "person" (the profile file, ~/.claude/settings.json). A file's state is a
     version number; each Edit makes a new version, and a version stands for
     the hash of the file's hooks.
   - The trust file holds the folder flag and, per file, the version the person
     approved (None when there is none).
   - A snapshot holds, per file, the version it read and whether that version
     ran when it was read. A hook starts with the snapshot's version: that is
     the command the process runs.
   - The scripts a hook runs are not modelled: the folder's trust covers them.
   - Nothing else changes the trust file: fx's own agent cannot run the trust
     step (refusedForAgent), and its file tools refuse the trust file.

   Constants select the design or a planted defect:
     MaxEdits         edits per file
     Surfaces         the surfaces: TUI, fx ask, ACP, subagents (model values)
     SkipSurface      a surface that starts hooks with no check at all, or a
                      model value outside Surfaces (the design)
     CheckBeforeRun   TRUE: the check right before each start (HoldGate);
                      FALSE: the decision of the last load only
     CompareSnapshot  TRUE: the check right before a start also requires the
                      snapshot's version to be the file's version now *)
EXTENDS Naturals, TLC

CONSTANTS MaxEdits, Surfaces, SkipSurface, CheckBeforeRun, CompareSnapshot

Files == {"repo", "person"}
None == MaxEdits + 1
Versions == 0..MaxEdits
Owner(f) == IF f = "repo" THEN "repo" ELSE "person"

VARIABLES ver,           \* each file's version on disk
          folder,        \* the trust file says the person trusted this folder
          approved,      \* the version of each file the trust file approves, or None
          listed,        \* the versions the person's last review listed, or None
          snap,          \* each surface's snapshot: the version it read of each file, or None
          snapRuns,      \* whether that version ran when the snapshot read it
          ranUntrusted,  \* a repo hook started while the folder was not trusted
          ranUnapproved  \* a hook started from a version the person did not approve

vars == <<ver, folder, approved, listed, snap, snapRuns, ranUntrusted, ranUnapproved>>

TypeOK ==
    /\ ver \in [Files -> Versions]
    /\ folder \in BOOLEAN
    /\ approved \in [Files -> Versions \cup {None}]
    /\ listed \in [Files -> Versions \cup {None}]
    /\ snap \in [Surfaces -> [Files -> Versions \cup {None}]]
    /\ snapRuns \in [Surfaces -> [Files -> BOOLEAN]]
    /\ ranUntrusted \in BOOLEAN
    /\ ranUnapproved \in BOOLEAN

\* trust.decide: whether version v of file f runs with the trust file as it is.
Runs(f, v) == (Owner(f) = "repo" => folder) /\ approved[f] = v

Init ==
    /\ ver = [f \in Files |-> 0]
    /\ folder = FALSE
    /\ approved = [f \in Files |-> None]
    /\ listed = [f \in Files |-> None]
    /\ snap = [s \in Surfaces |-> [f \in Files |-> None]]
    /\ snapRuns = [s \in Surfaces |-> [f \in Files |-> FALSE]]
    /\ ranUntrusted = FALSE
    /\ ranUnapproved = FALSE

\* The repo writer, or an editor, changes the hooks of one file.
Edit(f) ==
    /\ ver[f] < MaxEdits
    /\ ver' = [ver EXCEPT ![f] = @ + 1]
    /\ UNCHANGED <<folder, approved, listed, snap, snapRuns, ranUntrusted, ranUnapproved>>

\* folder_trust.review: the person reads the list of each file as it is now.
Review ==
    /\ listed' = ver
    /\ UNCHANGED <<ver, folder, approved, snap, snapRuns, ranUntrusted, ranUnapproved>>

\* folder_trust.apply: under the lock, each listed file is read again; a file that
\* changed since the review refuses the whole step (HooksChanged).
Apply ==
    /\ \A f \in Files : listed[f] # None
    /\ IF listed = ver
       THEN /\ folder' = TRUE
            /\ approved' = listed
       ELSE UNCHANGED <<folder, approved>>
    /\ listed' = [f \in Files |-> None]
    /\ UNCHANGED <<ver, snap, snapRuns, ranUntrusted, ranUnapproved>>

\* folder_trust.untrust: the folder and its repo files' approvals go; the person's
\* own file keeps its approval.
Untrust ==
    /\ folder' = FALSE
    /\ approved' = [approved EXCEPT !["repo"] = None]
    /\ UNCHANGED <<ver, listed, snap, snapRuns, ranUntrusted, ranUnapproved>>

\* loader.load: at a surface's start and at each turn's refresh.
Load(s) ==
    /\ snap' = [snap EXCEPT ![s] = ver]
    /\ snapRuns' = [snapRuns EXCEPT ![s] = [f \in Files |-> Runs(f, ver[f])]]
    /\ UNCHANGED <<ver, folder, approved, listed, ranUntrusted, ranUnapproved>>

\* loader.stateNow: the check right before a hook starts.
CheckNow(s, f) ==
    /\ CompareSnapshot => ver[f] = snap[s][f]
    /\ Runs(f, ver[f])

\* Runtime.dispatch through HoldGate: surface s starts file f's hook from its snapshot.
Start(s, f) ==
    /\ snap[s][f] # None
    /\ s = SkipSurface \/ snapRuns[s][f]
    /\ s = SkipSurface \/ ~CheckBeforeRun \/ CheckNow(s, f)
    /\ ranUntrusted' = (ranUntrusted \/ (Owner(f) = "repo" /\ ~folder))
    /\ ranUnapproved' = (ranUnapproved \/ approved[f] # snap[s][f])
    /\ UNCHANGED <<ver, folder, approved, listed, snap, snapRuns>>

Next ==
    \/ \E f \in Files : Edit(f)
    \/ Review
    \/ Apply
    \/ Untrust
    \/ \E s \in Surfaces : Load(s)
    \/ \E s \in Surfaces, f \in Files : Start(s, f)

Spec == Init /\ [][Next]_vars

\* The surfaces follow one rule, so any order of them is the same model (the design's configs only).
SurfaceSymmetry == Permutations(Surfaces)

\* F1: a hook from repo content runs only in a folder the person trusted, on every surface.
NoRepoHookInUntrustedFolder == ~ranUntrusted

\* F3: a hook runs only from the hooks of a file as the person approved them.
NoHookFromChangedFile == ~ranUnapproved

=============================================================================
