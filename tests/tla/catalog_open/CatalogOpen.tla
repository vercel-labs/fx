------------------------------ MODULE CatalogOpen ------------------------------
(***************************************************************************)
(* The model catalog on the chat-open path: fx processes (ACP or fx ask)   *)
(* that start, read and write the one saved catalog file, crash at any     *)
(* step, and answer requests that read the catalog, while AI Gateway's     *)
(* catalog changes (src/core/gateway/saved_catalog.zig,                    *)
(* saved_catalog_plan.zig, and CapabilityResolver in gateway_provider.zig).*)
(*                                                                         *)
(* A process starts its catalog load at start (ACP `initialize`). In       *)
(* design "b" it first reads the saved file: one for its team that is not  *)
(* older than a day answers at once, and a young one needs no load. A      *)
(* load that fetches the team's catalog lands at once, then writes a       *)
(* temporary file and renames it over the saved one before it ends. A      *)
(* request takes a load that has landed, goes on with the catalog it holds *)
(* while a load runs, and waits only when it holds none. Design "a" reads  *)
(* and writes no file.                                                     *)
(*                                                                         *)
(* With OtherProvider, a process can also open a chat saved on another     *)
(* provider or access (ACP session/load): the resolver takes that          *)
(* catalog on the caller's thread and leaves a load started for this one,  *)
(* cancelled and never taken. Request is a request for the server's own    *)
(* provider, and another provider's catalog does not answer it. With       *)
(* StartChecks, initialize's --effort, --fast or ultrafast_mode check      *)
(* reads the catalog first, and a fetched catalog's Token Pass marks       *)
(* answer before the check reads the start model. design-other.cfg turns   *)
(* both on for one process.                                                *)
(*                                                                         *)
(* Mutants (design "b"):                                                   *)
(*   "no-rename"          - the load writes the saved file in place.       *)
(*   "ignore-team"        - a start reads another team's file.             *)
(*   "use-old"            - a start uses a file older than a day.          *)
(*   "wait-with-catalog"  - a request with a catalog waits for a load.     *)
(*   "saved-marks-answer" - a saved catalog's Token Pass marks answer      *)
(*                          for the team.                                  *)
(*   "skip-landed"        - a request leaves a load that has landed.       *)
(*   "save-before-land"   - a load lands only after its save.              *)
(*   "check-before-answer" - initialize's check reads the start model      *)
(*                          before the catalog's Token Pass marks answer.  *)
(*   "other-catalog-skips-load" - a request goes on with another           *)
(*                          provider's catalog instead of its first load.  *)
(*   "keep-other-load"    - opening another provider's chat leaves this    *)
(*                          provider's load running, to be taken later.    *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Procs, Teams, MaxVersion, Design, Mutant, OtherProvider, StartChecks

Ages == {"young", "due", "old"}
NextAge == [young |-> "due", due |-> "old", old |-> "old"]
NoCatalog == [src |-> "none", team |-> "none", version |-> 0]
\* Another provider's catalog, which says nothing about this one.
OtherCatalog == [src |-> "other", team |-> "none", version |-> 0]
\* "pending": initialize has a check that reads the catalog.
CheckStates == {"none", "pending", "done"}
CheckStarts == IF StartChecks THEN {"none", "pending"} ELSE {"none"}
\* "saving": a load that waits for its save before it lands ("save-before-land").
LoadStates == {"none", "running", "saving", "landed", "failed"}
SaveStates == {"none", "writing", "renaming"}

VARIABLES
    file,        \* the saved file: [present, whole, team, version, age]
    gw,          \* the catalog version AI Gateway serves now
    up,          \* [Procs -> BOOLEAN]: the process runs
    team,        \* [Procs -> Teams]: its credential's team
    cat,         \* [Procs -> [src, team, version]]: the catalog it holds
    load,        \* [Procs -> LoadStates]
    save,        \* [Procs -> SaveStates]: the save its load's thread runs
    loadVer,     \* [Procs -> 0..MaxVersion]: what its load fetched
    waiting,     \* [Procs -> BOOLEAN]: a request waits for the load
    warm,        \* [Procs -> BOOLEAN]: it started with a usable saved file
    usedAge,     \* [Procs -> {"none"} \cup Ages]: the age of the file it used
    answer,      \* [Procs -> {"none", "fetched", "saved"}]: whose marks answered Token Pass
    stale,       \* [Procs -> BOOLEAN]: a request after a load ended kept the older catalog
    check,       \* [Procs -> CheckStates]: initialize's check
    checkedEarly,\* [Procs -> BOOLEAN]: the check read the start model before fetched marks answered
    leftLoad,    \* [Procs -> BOOLEAN]: the load started before another provider's catalog was taken
    tookLeft,    \* [Procs -> BOOLEAN]: a request took such a load, landed or failed
    blind,       \* [Procs -> BOOLEAN]: a request went on with only another provider's catalog
    leftSave,    \* [Procs -> SaveStates]: the save of a load that was left while it saved
    leftVer      \* [Procs -> 0..MaxVersion]: what that load fetched

vars == <<file, gw, up, team, cat, load, save, loadVer, waiting, warm, usedAge, answer, stale,
          check, checkedEarly, leftLoad, tookLeft, blind, leftSave, leftVer>>
\* The variables only OtherProvider and StartChecks use.
switchVars == <<check, checkedEarly, leftLoad, tookLeft, blind, leftSave, leftVer>>

TypeOK ==
    /\ file \in [present : BOOLEAN, whole : BOOLEAN, team : Teams \cup {"none"},
                 version : 0..MaxVersion, age : Ages]
    /\ gw \in 1..MaxVersion
    /\ up \in [Procs -> BOOLEAN]
    /\ team \in [Procs -> Teams]
    /\ cat \in [Procs -> [src : {"none", "saved", "fetched", "other"}, team : Teams \cup {"none"}, version : 0..MaxVersion]]
    /\ load \in [Procs -> LoadStates]
    /\ save \in [Procs -> SaveStates]
    /\ loadVer \in [Procs -> 0..MaxVersion]
    /\ waiting \in [Procs -> BOOLEAN]
    /\ warm \in [Procs -> BOOLEAN]
    /\ usedAge \in [Procs -> {"none"} \cup Ages]
    /\ answer \in [Procs -> {"none", "fetched", "saved"}]
    /\ stale \in [Procs -> BOOLEAN]
    /\ check \in [Procs -> CheckStates]
    /\ checkedEarly \in [Procs -> BOOLEAN]
    /\ leftLoad \in [Procs -> BOOLEAN]
    /\ tookLeft \in [Procs -> BOOLEAN]
    /\ blind \in [Procs -> BOOLEAN]
    /\ leftSave \in [Procs -> SaveStates]
    /\ leftVer \in [Procs -> 0..MaxVersion]

\* fx may find no saved file, or one an earlier run saved.
Init ==
    /\ file \in {[present |-> FALSE, whole |-> TRUE, team |-> "none", version |-> 0, age |-> "young"]}
              \cup [present : {TRUE}, whole : {TRUE}, team : Teams, version : {1}, age : Ages]
    /\ gw = 1
    /\ up = [p \in Procs |-> FALSE]
    /\ team \in [Procs -> Teams]
    /\ cat = [p \in Procs |-> NoCatalog]
    /\ load = [p \in Procs |-> "none"]
    /\ save = [p \in Procs |-> "none"]
    /\ loadVer = [p \in Procs |-> 0]
    /\ waiting = [p \in Procs |-> FALSE]
    /\ warm = [p \in Procs |-> FALSE]
    /\ usedAge = [p \in Procs |-> "none"]
    /\ answer = [p \in Procs |-> "none"]
    /\ stale = [p \in Procs |-> FALSE]
    /\ check = [p \in Procs |-> "none"]
    /\ checkedEarly = [p \in Procs |-> FALSE]
    /\ leftLoad = [p \in Procs |-> FALSE]
    /\ tookLeft = [p \in Procs |-> FALSE]
    /\ blind = [p \in Procs |-> FALSE]
    /\ leftSave = [p \in Procs |-> "none"]
    /\ leftVer = [p \in Procs |-> 0]

\* The process holds a catalog for its own provider and team.
Holds(p) == cat[p].src \in {"saved", "fetched"}

\* A request takes the load: one started before another provider's catalog
\* was taken counts against LeftLoadNeverTaken.
TakeLoad(p) ==
    /\ tookLeft' = [tookLeft EXCEPT ![p] = tookLeft[p] \/ leftLoad[p]]
    /\ leftLoad' = [leftLoad EXCEPT ![p] = FALSE]

\* saved_catalog.load and saved_catalog_plan.start: a whole file for the
\* team that is not older than a day.
GoodFile(t) == file.present /\ file.whole /\ file.team = t /\ file.age # "old"

Usable(t) ==
    /\ Design = "b"
    /\ file.present /\ file.whole
    /\ file.team = t \/ Mutant = "ignore-team"
    /\ file.age # "old" \/ Mutant = "use-old"

Start(p) ==
    /\ ~up[p]
    /\ \E c \in CheckStarts : check' = [check EXCEPT ![p] = c]
    /\ \E t \in Teams :
        /\ team' = [team EXCEPT ![p] = t]
        /\ warm' = [warm EXCEPT ![p] = GoodFile(t)]
        /\ IF Usable(t)
           THEN /\ cat' = [cat EXCEPT ![p] = [src |-> "saved", team |-> file.team, version |-> file.version]]
                /\ usedAge' = [usedAge EXCEPT ![p] = file.age]
                \* A young saved catalog needs no load until it is due.
                /\ load' = [load EXCEPT ![p] = IF file.age = "young" THEN "none" ELSE "running"]
           ELSE /\ cat' = [cat EXCEPT ![p] = NoCatalog]
                /\ usedAge' = [usedAge EXCEPT ![p] = "none"]
                /\ load' = [load EXCEPT ![p] = "running"]
    /\ up' = [up EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<file, gw, save, loadVer, waiting, answer, stale, checkedEarly, leftLoad, tookLeft, blind,
                   leftSave, leftVer>>

\* The load's request answers with what AI Gateway serves now. In design
\* "b" the catalog lands at once and the load's thread then saves it. One
\* save at a time per process: a later load fetches after the earlier one's
\* save, which in fx only orders two renames that each replace the file whole.
Fetched(p) ==
    /\ up[p] /\ load[p] = "running" /\ save[p] = "none"
    /\ loadVer' = [loadVer EXCEPT ![p] = gw]
    /\ IF Design = "b"
       THEN /\ save' = [save EXCEPT ![p] = "writing"]
            /\ load' = [load EXCEPT ![p] = IF Mutant = "save-before-land" THEN "saving" ELSE "landed"]
       ELSE /\ load' = [load EXCEPT ![p] = "landed"]
            /\ UNCHANGED save
    /\ UNCHANGED <<file, gw, up, team, cat, waiting, warm, usedAge, answer, stale, switchVars>>

FetchFailed(p) ==
    /\ up[p] /\ load[p] = "running"
    /\ load' = [load EXCEPT ![p] = "failed"]
    /\ UNCHANGED <<file, gw, up, team, cat, save, loadVer, waiting, warm, usedAge, answer, stale, switchVars>>

\* durableReplaceVerified writes a temporary file of its own first.
WriteTemp(p) ==
    /\ up[p] /\ save[p] = "writing"
    /\ IF Mutant = "no-rename"
       THEN file' = [file EXCEPT !.present = TRUE, !.whole = FALSE]
       ELSE UNCHANGED file
    /\ save' = [save EXCEPT ![p] = "renaming"]
    /\ UNCHANGED <<gw, up, team, cat, load, loadVer, waiting, warm, usedAge, answer, stale, switchVars>>

\* The rename replaces the file whole, and the load's thread ends after it.
Rename(p) ==
    /\ up[p] /\ save[p] = "renaming"
    /\ file' = [present |-> TRUE, whole |-> TRUE, team |-> team[p], version |-> loadVer[p], age |-> "young"]
    /\ save' = [save EXCEPT ![p] = "none"]
    /\ load' = [load EXCEPT ![p] = IF load[p] = "saving" THEN "landed" ELSE load[p]]
    /\ UNCHANGED <<gw, up, team, cat, loadVer, waiting, warm, usedAge, answer, stale, switchVars>>

\* saved_catalog_plan.request for a request that reads the server's own
\* provider's catalog: session/new, session/load, set_config_option, or a
\* prompt's start. Requests come after initialize.
Request(p) ==
    /\ up[p] /\ ~waiting[p] /\ check[p] # "pending"
    /\ IF load[p] = "landed" /\ Mutant # "skip-landed"
       THEN /\ cat' = [cat EXCEPT ![p] = [src |-> "fetched", team |-> team[p], version |-> loadVer[p]]]
            /\ load' = [load EXCEPT ![p] = "none"]
            /\ TakeLoad(p)
            /\ UNCHANGED <<waiting, blind>>
       ELSE IF load[p] = "failed"
       THEN \* A failed load leaves the catalog fx holds; with none, the request answers from fallbacks.
            /\ load' = [load EXCEPT ![p] = "none"]
            /\ TakeLoad(p)
            /\ UNCHANGED <<cat, waiting, blind>>
       ELSE IF Holds(p) \/ (cat[p].src = "other" /\ Mutant = "other-catalog-skips-load")
       THEN IF Mutant = "wait-with-catalog" /\ load[p] \in {"running", "saving"}
            THEN /\ waiting' = [waiting EXCEPT ![p] = TRUE]
                 /\ UNCHANGED <<cat, load, leftLoad, tookLeft, blind>>
            ELSE \* Go on; a due catalog starts a load in the background.
                 /\ \/ /\ load[p] = "none"
                       /\ load' = [load EXCEPT ![p] = "running"]
                       /\ leftLoad' = [leftLoad EXCEPT ![p] = FALSE]
                    \/ UNCHANGED <<load, leftLoad>>
                 /\ blind' = [blind EXCEPT ![p] = blind[p] \/ cat[p].src = "other"]
                 /\ UNCHANGED <<cat, waiting, tookLeft>>
       ELSE \* No catalog for its own provider: wait for a load, starting one if none runs.
            /\ waiting' = [waiting EXCEPT ![p] = TRUE]
            /\ load' = [load EXCEPT ![p] = IF load[p] = "none" THEN "running" ELSE load[p]]
            /\ leftLoad' = [leftLoad EXCEPT ![p] = IF load[p] = "none" THEN FALSE ELSE leftLoad[p]]
            /\ UNCHANGED <<cat, tookLeft, blind>>
    /\ stale' = [stale EXCEPT ![p] = stale[p] \/ (load[p] = "landed" /\ cat'[p].version < loadVer[p])]
    /\ UNCHANGED <<file, gw, up, team, save, loadVer, warm, usedAge, answer, check, checkedEarly, leftSave, leftVer>>

\* A waiting request ends when the load ends, either way.
Served(p) ==
    /\ up[p] /\ waiting[p] /\ load[p] \in {"landed", "failed"}
    /\ cat' = [cat EXCEPT ![p] = IF load[p] = "landed"
                                 THEN [src |-> "fetched", team |-> team[p], version |-> loadVer[p]]
                                 ELSE cat[p]]
    /\ load' = [load EXCEPT ![p] = "none"]
    /\ waiting' = [waiting EXCEPT ![p] = FALSE]
    /\ TakeLoad(p)
    /\ UNCHANGED <<file, gw, up, team, save, loadVer, warm, usedAge, answer, stale, check, checkedEarly, blind,
                   leftSave, leftVer>>

\* initialize's --effort, --fast or ultrafast_mode check reads the model a new
\* session starts on, so it reads the catalog first: the one the process
\* holds, or its first load once that ends. A fetched catalog's Token Pass
\* marks can change that model, so they answer first (takeTokenPassAnswer).
InitCheck(p) ==
    /\ up[p] /\ check[p] = "pending"
    /\ Holds(p) \/ load[p] \in {"landed", "failed"}
    /\ LET read == IF load[p] = "landed"
                   THEN [src |-> "fetched", team |-> team[p], version |-> loadVer[p]]
                   ELSE cat[p]
       IN /\ cat' = [cat EXCEPT ![p] = read]
          /\ IF Mutant = "check-before-answer"
             THEN /\ checkedEarly' = [checkedEarly EXCEPT ![p] = read.src = "fetched" /\ answer[p] = "none"]
                  /\ UNCHANGED answer
             ELSE /\ answer' = [answer EXCEPT ![p] = IF read.src = "fetched" /\ answer[p] = "none"
                                                     THEN "fetched" ELSE answer[p]]
                  /\ UNCHANGED checkedEarly
    /\ load' = [load EXCEPT ![p] = IF load[p] \in {"landed", "failed"} THEN "none" ELSE load[p]]
    /\ check' = [check EXCEPT ![p] = "done"]
    /\ UNCHANGED <<file, gw, up, team, save, loadVer, waiting, warm, usedAge, stale, leftLoad, tookLeft, blind,
                   leftSave, leftVer>>

\* session/load of a chat saved on another provider or access, after
\* initialize: the resolver takes that catalog on the caller's thread, as
\* every provider but AI Gateway's loads, and the saved catalog this process
\* started with is no longer held. A load started for this provider is left,
\* cancelled and never taken (CapabilityResolver.leaveLoadForOtherAccess).
\* A load left before it lands saves nothing (CatalogLoad.entriesToSave);
\* one left while it saves ends that save on its own thread
\* (CapabilityResolver.ending_loads), and a later load does not wait for it.
\* The model keeps one such save per process.
OpenOther(p) ==
    /\ OtherProvider
    /\ up[p] /\ ~waiting[p] /\ check[p] # "pending" /\ cat[p].src # "other"
    /\ cat' = [cat EXCEPT ![p] = OtherCatalog]
    /\ warm' = [warm EXCEPT ![p] = FALSE]
    /\ IF Mutant = "keep-other-load"
       THEN /\ leftLoad' = [leftLoad EXCEPT ![p] = leftLoad[p] \/ load[p] \in {"running", "landed", "failed"}]
            /\ UNCHANGED <<load, save, loadVer, leftSave, leftVer>>
       ELSE /\ save[p] = "none" \/ leftSave[p] = "none"
            /\ load' = [load EXCEPT ![p] = IF load[p] \in {"running", "landed", "failed"} THEN "none" ELSE load[p]]
            /\ IF save[p] # "none"
               THEN /\ leftSave' = [leftSave EXCEPT ![p] = save[p]]
                    /\ leftVer' = [leftVer EXCEPT ![p] = loadVer[p]]
                    /\ save' = [save EXCEPT ![p] = "none"]
               ELSE UNCHANGED <<save, leftSave, leftVer>>
            /\ UNCHANGED <<leftLoad, loadVer>>
    /\ UNCHANGED <<file, gw, up, team, waiting, usedAge, answer, stale, check, checkedEarly, tookLeft, blind>>

\* The left load's save, as WriteTemp and Rename.
WriteTempLeft(p) ==
    /\ up[p] /\ leftSave[p] = "writing"
    /\ IF Mutant = "no-rename"
       THEN file' = [file EXCEPT !.present = TRUE, !.whole = FALSE]
       ELSE UNCHANGED file
    /\ leftSave' = [leftSave EXCEPT ![p] = "renaming"]
    /\ UNCHANGED <<gw, up, team, cat, load, save, loadVer, waiting, warm, usedAge, answer, stale,
                   check, checkedEarly, leftLoad, tookLeft, blind, leftVer>>

RenameLeft(p) ==
    /\ up[p] /\ leftSave[p] = "renaming"
    /\ file' = [present |-> TRUE, whole |-> TRUE, team |-> team[p], version |-> leftVer[p], age |-> "young"]
    /\ leftSave' = [leftSave EXCEPT ![p] = "none"]
    /\ UNCHANGED <<gw, up, team, cat, load, save, loadVer, waiting, warm, usedAge, answer, stale,
                   check, checkedEarly, leftLoad, tookLeft, blind, leftVer>>

\* token_pass_team.catalogAnswers: only a fetched catalog's marks answer.
MarksAnswer(p) ==
    /\ up[p] /\ answer[p] = "none" /\ Holds(p)
    /\ cat[p].src = "fetched" \/ Mutant = "saved-marks-answer"
    /\ answer' = [answer EXCEPT ![p] = cat[p].src]
    /\ UNCHANGED <<file, gw, up, team, cat, load, save, loadVer, waiting, warm, usedAge, stale, switchVars>>

\* kill -9 at any step: the saved file stays as it is, and a temporary file
\* written before the rename is left beside it.
Crash(p) ==
    /\ up[p]
    /\ up' = [up EXCEPT ![p] = FALSE]
    /\ cat' = [cat EXCEPT ![p] = NoCatalog]
    /\ load' = [load EXCEPT ![p] = "none"]
    /\ save' = [save EXCEPT ![p] = "none"]
    /\ loadVer' = [loadVer EXCEPT ![p] = 0]
    /\ waiting' = [waiting EXCEPT ![p] = FALSE]
    /\ warm' = [warm EXCEPT ![p] = FALSE]
    /\ usedAge' = [usedAge EXCEPT ![p] = "none"]
    /\ answer' = [answer EXCEPT ![p] = "none"]
    /\ stale' = [stale EXCEPT ![p] = FALSE]
    /\ check' = [check EXCEPT ![p] = "none"]
    /\ checkedEarly' = [checkedEarly EXCEPT ![p] = FALSE]
    /\ leftLoad' = [leftLoad EXCEPT ![p] = FALSE]
    /\ tookLeft' = [tookLeft EXCEPT ![p] = FALSE]
    /\ blind' = [blind EXCEPT ![p] = FALSE]
    /\ leftSave' = [leftSave EXCEPT ![p] = "none"]
    /\ leftVer' = [leftVer EXCEPT ![p] = 0]
    /\ UNCHANGED <<file, gw, team>>

Age ==
    /\ file.present /\ file.age # "old"
    /\ file' = [file EXCEPT !.age = NextAge[file.age]]
    /\ UNCHANGED <<gw, up, team, cat, load, save, loadVer, waiting, warm, usedAge, answer, stale, switchVars>>

CatalogChanges ==
    /\ gw < MaxVersion
    /\ gw' = gw + 1
    /\ UNCHANGED <<file, up, team, cat, load, save, loadVer, waiting, warm, usedAge, answer, stale, switchVars>>

Next ==
    \/ \E p \in Procs :
        \/ Start(p) \/ Fetched(p) \/ FetchFailed(p) \/ WriteTemp(p) \/ Rename(p)
        \/ Request(p) \/ Served(p) \/ InitCheck(p) \/ OpenOther(p) \/ WriteTempLeft(p) \/ RenameLeft(p)
        \/ MarksAnswer(p) \/ Crash(p)
    \/ Age
    \/ CatalogChanges

Spec == Init /\ [][Next]_vars

\* The load runs to its end; a crash may come first.
FairSpec ==
    /\ Spec
    /\ \A p \in Procs : WF_vars(Fetched(p) \/ FetchFailed(p)) /\ WF_vars(WriteTemp(p)) /\ WF_vars(Rename(p)) /\ WF_vars(Served(p))
    /\ \A p \in Procs : WF_vars(WriteTempLeft(p)) /\ WF_vars(RenameLeft(p))

-----------------------------------------------------------------------------
\* A reader always finds the saved file whole: a crash leaves the old file
\* or the new one (RULES.md R3.4).
FileWhole == file.present => file.whole

\* No process uses another team's catalog.
OwnTeamOnly == \A p \in Procs : Holds(p) => cat[p].team = team[p]

\* A saved catalog older than a day never answers.
NeverOlderThanADay == \A p \in Procs : usedAge[p] # "old"

\* Once a process holds a catalog for its team, no request waits for the
\* network.
NeverWaitWithCatalog == \A p \in Procs : waiting[p] => ~Holds(p)

\* A start with a usable saved file never waits (what design "a" lacks).
WarmStartNeverWaits == \A p \in Procs : waiting[p] => ~warm[p]

\* A saved catalog's Token Pass marks never answer for the team.
SavedMarksNeverAnswer == \A p \in Procs : answer[p] # "saved"

\* The first request after a load lands takes its catalog.
LandedTakenNext == \A p \in Procs : ~stale[p]

\* A request that waits for a load never waits for that load's save.
NeverWaitForSave == \A p \in Procs : waiting[p] /\ save[p] # "none" => load[p] \in {"landed", "failed"}

\* initialize checks --effort, --fast and ultrafast_mode against the model
\* a new session starts on: a fetched catalog's Token Pass marks answer
\* before the check reads the model.
ChecksReadAnsweredModel == \A p \in Procs : ~checkedEarly[p]

\* Another provider's catalog never answers a request for the server's own
\* provider: the request waits for its own first load instead.
OtherCatalogNeverAnswers == \A p \in Procs : ~blind[p]

\* A load started before another provider's catalog was taken is never
\* taken, landed or failed: a later request loads its own.
LeftLoadNeverTaken == \A p \in Procs : ~tookLeft[p]

\* A waiting request ends.
WaitEnds == \A p \in Procs : waiting[p] ~> ~waiting[p]
=============================================================================
