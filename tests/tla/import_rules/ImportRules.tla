---------------------------- MODULE ImportRules ----------------------------
(***************************************************************************)
(* The import rules of fx's source tree. The import graph is the state and *)
(* each pull request is one step.                                          *)
(*                                                                         *)
(* libfx is what the libfx roots reach through engine files. A crossing is *)
(* an edge from a file libfx reaches that way into a CLI-side file. The    *)
(* walk stops at the CLI side, so an engine file reached only through a    *)
(* CLI file is not part of libfx, and cutting a crossing removes           *)
(* everything libfx reached through it. The baseline lists the crossings   *)
(* that may still exist. A module with a front door is reached from        *)
(* outside only through that door.                                         *)
(*                                                                         *)
(* A pull request makes one change to the code and may drop baseline       *)
(* lines; no change adds one. The guard takes the pull request only when,  *)
(* after it, the crossings are exactly the baseline and every edge into a  *)
(* module from outside ends at the module's door.                          *)
(*                                                                         *)
(* The rules are stated on the graph itself (Walk, Crossings). The guard   *)
(* is stated on its own view (GuardSide, GuardWalk, GuardCrossings,        *)
(* GuardDoorsOK), which in this design reads the graph the same way. Each  *)
(* planted bug in tests/tla/drivers/import_rules/check-spec.ts changes     *)
(* one line of the guard or of a change, and the named rule must catch it. *)
(*                                                                         *)
(* scripts/import_graph.py reads the real graph, and                       *)
(* tests/tla/drivers/import_rules/driver.ts checks a base commit and a     *)
(* head against these rules through ImportRulesTrace.tla.                  *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Files,        \* every file the model knows, present or not
    Roots,        \* the libfx roots
    Places,       \* the folders a file can sit in, as far as the rules care
    PlaceSide,    \* [Places -> {"engine", "cli"}]: the side a folder is on
    PlaceModule,  \* [Places -> Modules \cup {"none"}]: the module a folder is in
    Doors,        \* [Modules -> Files]: each module's front door
    InitPresent,  \* the files at the start
    InitImports,  \* [Files -> SUBSET Files]: the imports at the start
    InitHome,     \* [Files -> Places]: the folders at the start
    Guarded,      \* FALSE models fx before the guard
    MaxChanges    \* the number of pull requests in a behavior of Spec

Modules == DOMAIN Doors

VARIABLES
    present,   \* the files that exist
    imports,   \* [Files -> SUBSET Files]: the files each file imports
    home,      \* [Files -> Places]: the folder each file sits in
    baseline,  \* the crossings the guard still allows
    changes    \* the pull requests taken so far

vars == <<present, imports, home, baseline, changes>>

Side(f) == PlaceSide[home[f]]
ModuleOf(f) == PlaceModule[home[f]]

\* The import edges, as <<from, to>> pairs.
Edges == UNION {{<<a, b>> : b \in imports[a]} : a \in present}

RECURSIVE ReachFrom(_, _, _)
ReachFrom(seen, frontier, through) ==
    IF frontier = {} THEN seen
    ELSE LET next == UNION {imports[a] \cap through : a \in frontier} \ seen
         IN ReachFrom(seen \cup next, next, through)

\* The least set that holds `from` and every file of `through` that a file in
\* it imports.
Reach(from, through) == ReachFrom(from, from, through)

Engine == {f \in present : Side(f) = "engine"}

\* What libfx reaches: the walk from the libfx roots through engine files.
Walk == Reach(Roots \cap Engine, Engine)

\* The LET keeps TLC from walking again for each edge.
Crossings == LET walk == Walk IN {e \in Edges : e[1] \in walk /\ Side(e[2]) = "cli"}

\* An edge into a module from a file outside it.
Inbound(e) == ModuleOf(e[2]) # "none" /\ ModuleOf(e[1]) # ModuleOf(e[2])

-----------------------------------------------------------------------------
(* The guard's view of the graph. *)

GuardSide(f) == PlaceSide[home[f]]
GuardEngine == {f \in present : GuardSide(f) = "engine"}
GuardWalk == Reach(Roots \cap GuardEngine, GuardEngine)
GuardCrossings ==
    LET walk == GuardWalk
    IN {e \in Edges : e[1] \in walk /\ GuardSide(e[1]) = "engine" /\ GuardSide(e[2]) = "cli"}
GuardDoorsOK == \A e \in Edges : Inbound(e) => e[2] = Doors[ModuleOf(e[2])]
GuardOK == GuardCrossings = baseline /\ GuardDoorsOK

-----------------------------------------------------------------------------
(* The changes a pull request makes to the code. *)

AddImport(a, b) ==
    /\ a \in present
    /\ b \in present
    /\ a # b
    /\ b \notin imports[a]
    /\ imports' = [imports EXCEPT ![a] = @ \cup {b}]
    /\ UNCHANGED <<present, home>>

RemoveImport(a, b) ==
    /\ b \in imports[a]
    /\ imports' = [imports EXCEPT ![a] = @ \ {b}]
    /\ UNCHANGED <<present, home>>

\* A new file starts with no imports and nothing imports it.
AddFile(f, p) ==
    /\ f \notin present
    /\ present' = present \cup {f}
    /\ home' = [home EXCEPT ![f] = p]
    /\ UNCHANGED imports

\* Only a file with no edges can go.
DeleteFile(f) ==
    /\ f \in present
    /\ imports[f] = {}
    /\ \A a \in present : f \notin imports[a]
    /\ present' = present \ {f}
    /\ UNCHANGED <<imports, home>>

\* A git mv: the file keeps its edges and takes its new folder's side and
\* module.
Move(f, p) ==
    /\ f \in present
    /\ p # home[f]
    /\ home' = [home EXCEPT ![f] = p]
    /\ UNCHANGED <<present, imports>>

AnyChange ==
    \/ \E a, b \in Files : AddImport(a, b)
    \/ \E a, b \in Files : RemoveImport(a, b)
    \/ \E f \in Files, p \in Places : AddFile(f, p)
    \/ \E f \in Files : DeleteFile(f)
    \/ \E f \in Files, p \in Places : Move(f, p)

\* A pull request drops any of the baseline lines. No change adds one.
DropLines == \E gone \in SUBSET baseline : baseline' = baseline \ gone

\* The guard takes a pull request only when it holds after it.
Merge == DropLines /\ (Guarded => GuardOK')

-----------------------------------------------------------------------------

\* The first baseline is the guard's own list of the crossings.
Init ==
    /\ present = InitPresent
    /\ imports = InitImports
    /\ home = InitHome
    /\ baseline = GuardCrossings
    /\ changes = 0

Next ==
    /\ changes < MaxChanges
    /\ changes' = changes + 1
    /\ AnyChange
    /\ Merge

Spec == Init /\ [][Next]_vars

\* The cuts: each pull request removes an import, a crossing or not, and a
\* cut that removes one crossing import and drops its line is taken while one
\* is left. Spec checks the other changes; here they would only multiply the
\* states without adding a crossing.
CuttingNext ==
    /\ UNCHANGED changes
    /\ \E a, b \in Files : RemoveImport(a, b)
    /\ Merge

Cut ==
    /\ UNCHANGED changes
    /\ \E e \in baseline :
          /\ RemoveImport(e[1], e[2])
          /\ baseline' = baseline \ {e}
    /\ GuardOK'

CuttingSpec == Init /\ [][CuttingNext]_vars /\ WF_vars(Cut)

-----------------------------------------------------------------------------
(* The rules. *)

TypeOK ==
    /\ present \subseteq Files
    /\ imports \in [Files -> SUBSET present]
    /\ home \in [Files -> Places]
    /\ baseline \subseteq Files \X Files
    /\ changes \in Nat

\* No edge from libfx into the CLI side outside the baseline.
NoNewCrossing == Crossings \subseteq baseline

\* Every baseline line names a crossing that exists.
NoStaleLine == baseline \subseteq Crossings

\* The baseline only shrinks.
BaselineShrinks == [][baseline' \subseteq baseline]_vars

\* Outside code reaches a module only through its front door.
FrontDoorOnly == \A e \in Edges : Inbound(e) => e[2] = Doors[ModuleOf(e[2])]

\* With no new imports, the cuts empty the baseline.
CutsFinish == <>(baseline = {})

=============================================================================
