---------------------------- MODULE IntercomSwitch ----------------------------
(***************************************************************************)
(* experimental.intercom, the personal switch for Intercom (FXC-4543).     *)
(*                                                                         *)
(* Actors: the person's `fx config set` and `unset`, hand edits of the     *)
(* profile's settings.json, a repository's .fx.json, a `workspaces` entry  *)
(* in the profile, and NProcs interactive fx processes that each read the  *)
(* switch once, when they start.                                           *)
(*                                                                         *)
(* Code: src/core/cli/cli_config.zig `change`, src/core/config/            *)
(* settings_store.zig `applyUserPatchToRoot`, src/core/config/             *)
(* config_runtime.zig (the experimental group's parse, `mergeSettings`,    *)
(* `dropWorkspaceEntryUnread`), src/core/config/startup_state.zig          *)
(* (`resolveSettings`, and the start that refuses a local profile with a   *)
(* malformed_settings diagnostic), and src/core/app/                       *)
(* app_bootstrap_runtime.zig, where a process reads the switch.            *)
(*                                                                         *)
(* The profile's value, as fx reads the file:                              *)
(*   absent, true, false  the key is missing or holds a JSON boolean       *)
(*   wrongType            the key holds another JSON value, such as "true" *)
(*   malformed            the file is not JSON fx can read as settings     *)
(*   unreadable           fx can't open it as a regular file               *)
(*                                                                         *)
(* Design "a" is the code: a value of the wrong type makes the whole       *)
(* profile invalid, as for every typed switch, so a launch refuses to      *)
(* start. Design "b" ignores a wrong-type intercom value alone, with a     *)
(* notice, and starts with Intercom off. "current" is fx before this       *)
(* change, which did not know the key. tests/tla/drivers/intercom/         *)
(* switch.ts walks the built fx along this model.                          *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    NProcs,  \* interactive fx processes that can run at once
    Design,  \* "current", "a", or "b"; see above
    Mutant,  \* "none", or the name of one planted bug
    Edits    \* TRUE: the profile, .fx.json, and a workspaces entry are also edited by hand

Procs == 1..NProcs
ProfileValues == {"absent", "true", "false", "wrongType", "malformed", "unreadable"}
LayerValues == {"absent", "true", "false"}
OnWords == {"on", "true"}
OffWords == {"off", "false"}
Words == OnWords \cup OffWords \cup {"yes"}
\* The files `fx config set` can save: JSON whose experimental group is an object.
Writable == {"absent", "true", "false", "wrongType"}
Broken == {"malformed", "unreadable"}

VARIABLES
    profile,   \* experimental.intercom at the profile's top level, as above
    entry,     \* experimental.intercom in this workspace's `workspaces` entry
    project,   \* experimental.intercom in the workspace's .fx.json
    kept,      \* the profile's other settings are still there
    procs,     \* each process: "down", or the value it read when it started
    result,    \* the last fx config command: "saved", "refused", or "none"
    launched,  \* the last start: "on", "off", "refused", or "none"
    act        \* the step taken, for the driver
vars == <<profile, entry, project, kept, procs, result, launched, act>>

TypeOK ==
    /\ profile \in ProfileValues
    /\ entry \in LayerValues
    /\ project \in LayerValues
    /\ kept \in BOOLEAN
    /\ procs \in [Procs -> {"down", "on", "off"}]
    /\ result \in {"none", "saved", "refused"}
    /\ launched \in {"none", "on", "off", "refused"}

Init ==
    /\ profile = "absent"
    /\ entry = "absent"
    /\ project = "absent"
    /\ kept = TRUE
    /\ procs = [p \in Procs |-> "down"]
    /\ result = "none"
    /\ launched = "none"
    /\ act = [name |-> "Init"]

\* The value a process reads when it starts.
Read ==
    CASE Mutant = "workspace-entry" /\ entry # "absent" -> IF entry = "true" THEN "on" ELSE "off"
      [] Mutant = "project" /\ project = "true" -> "on"
      [] Mutant = "lenient-type" /\ profile = "wrongType" -> "on"
      [] Mutant = "default-on" /\ profile = "absent" -> "on"
      [] OTHER -> IF profile = "true" /\ Design # "current" THEN "on" ELSE "off"

\* Whether a start goes on, and with what. fx refuses a profile it can't read
\* as JSON; design "a" also refuses one with a wrong-type value.
Outcome ==
    IF profile = "malformed" \/ (profile = "wrongType" /\ Design = "a")
    THEN "refused"
    ELSE Read

Saved(w) == IF (w \in OnWords) # (Mutant = "flip") THEN "true" ELSE "false"

Set(w) ==
    /\ act' = [name |-> "Set", word |-> w]
    /\ IF Design # "current" /\ w \in OnWords \cup OffWords /\ profile \in Writable
       THEN /\ profile' = Saved(w)
            /\ kept' = (kept /\ Mutant # "drop-others")
            /\ result' = "saved"
            /\ procs' = IF Mutant = "live-read"
                        THEN [p \in Procs |-> IF procs[p] = "down" THEN "down"
                                              ELSE IF Saved(w) = "true" THEN "on" ELSE "off"]
                        ELSE procs
       ELSE /\ result' = "refused"
            /\ procs' = procs
            /\ IF Mutant = "refused-write" /\ profile \in Writable
               THEN profile' = "false" /\ kept' = kept
               ELSE UNCHANGED <<profile, kept>>
    /\ UNCHANGED <<entry, project, launched>>

\* An unset also clears the key in every workspace entry, as the store does for
\* each path it removes (settings_store.zig `configWrittenPaths`); a set
\* leaves the entry, which fx never reads.
Unset ==
    /\ act' = [name |-> "Unset"]
    /\ IF Design # "current" /\ profile \in Writable
       THEN profile' = "absent" /\ entry' = "absent" /\ kept' = kept /\ result' = "saved"
       ELSE UNCHANGED <<profile, entry, kept>> /\ result' = "refused"
    /\ UNCHANGED <<project, procs, launched>>

\* A hand edit rewrites the file with the other settings; a broken file
\* holds no workspaces entry.
EditProfile(v) ==
    /\ Edits
    /\ v # profile
    /\ profile' = v
    /\ kept' = TRUE
    /\ entry' = IF v \in Broken \/ profile \in Broken THEN "absent" ELSE entry
    /\ result' = "none"
    /\ act' = [name |-> "EditProfile", value |-> v]
    /\ UNCHANGED <<project, procs, launched>>

EditEntry(v) ==
    /\ Edits
    /\ profile \notin Broken
    /\ v # entry
    /\ entry' = v
    /\ result' = "none"
    /\ act' = [name |-> "EditEntry", value |-> v]
    /\ UNCHANGED <<profile, project, kept, procs, launched>>

EditProject(v) ==
    /\ Edits
    /\ v # project
    /\ project' = v
    /\ result' = "none"
    /\ act' = [name |-> "EditProject", value |-> v]
    /\ UNCHANGED <<profile, entry, kept, procs, launched>>

Launch(p) ==
    /\ procs[p] = "down"
    /\ launched' = Outcome
    /\ procs' = [procs EXCEPT ![p] = IF Outcome = "refused" THEN "down" ELSE Outcome]
    /\ result' = "none"
    /\ act' = [name |-> "Launch", proc |-> p]
    /\ UNCHANGED <<profile, entry, project, kept>>

Quit(p) ==
    /\ procs[p] # "down"
    /\ procs' = [procs EXCEPT ![p] = "down"]
    /\ result' = "none"
    /\ act' = [name |-> "Quit", proc |-> p]
    /\ UNCHANGED <<profile, entry, project, kept, launched>>

Next ==
    \/ \E w \in Words : Set(w)
    \/ Unset
    \/ \E v \in ProfileValues : EditProfile(v)
    \/ \E v \in LayerValues : EditEntry(v) \/ EditProject(v)
    \/ \E p \in Procs : Launch(p) \/ Quit(p)

Spec == Init /\ [][Next]_vars

(* Rules *)

\* A start that goes on has Intercom on exactly when the profile's top level
\* holds the JSON boolean true: never from .fx.json, a workspaces entry, a
\* value of another type, or a missing key.
LaunchReadsOnlyProfileTrue ==
    [][act'.name = "Launch" /\ launched' # "refused" =>
        ((launched' = "on") = (profile = "true"))]_vars

\* A running process keeps the value it read when it started: a change takes
\* effect at its next launch.
RunningKeepsLaunchValue ==
    [][\A p \in Procs : procs[p] # "down" /\ procs'[p] # "down" => procs'[p] = procs[p]]_vars

\* on, true, off, and false save the JSON boolean they name.
SetSavesTheWord ==
    [][act'.name = "Set" /\ act'.word \in OnWords \cup OffWords /\ profile \in Writable =>
        /\ result' = "saved"
        /\ profile' = IF act'.word \in OnWords THEN "true" ELSE "false"]_vars

\* Any other word is refused.
OtherWordsRefused ==
    [][act'.name = "Set" /\ act'.word \notin OnWords \cup OffWords => result' = "refused"]_vars

\* A refused command writes nothing.
RefusedWritesNothing ==
    [][result' = "refused" => UNCHANGED <<profile, kept>>]_vars

\* A save keeps the profile's other settings.
OthersKept == profile \in Writable => kept

\* Design "b"'s extra promise: a value of the wrong type leaves Intercom off
\* and fx still starts. Design "a" breaks it on purpose (design-a-starts.cfg).
InvalidValueStillStarts ==
    [][act'.name = "Launch" /\ profile # "malformed" => launched' # "refused"]_vars
=============================================================================
