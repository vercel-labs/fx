-------------------------- MODULE FastTalkerSettings --------------------------
(***************************************************************************)
(* Where live steering v2's switch and the Fast Talker settings come from,  *)
(* and when they take effect (`src/core/config/experiments.zig`,            *)
(* `src/core/config/fast_talker.zig`, `src/core/config/config_runtime.zig`). *)
(*                                                                         *)
(* The personal profile, the project's `.fx.json`, and the profile's        *)
(* workspace entry each can say anything. A launch reads the profile's top  *)
(* level once: `experimental.live_steering` and `fast_talker`. Edits take   *)
(* effect at the next launch. A save of another setting keeps both. A       *)
(* steer resolves against the active provider's entry; with the switch off  *)
(* it stays v1. The provider and the main effort change while fx runs, the  *)
(* model catalog arrives late, and a fault can make the profile unreadable. *)
(*                                                                         *)
(* An entry is opaque here ("A", "B", or "none"); FastTalkerRoute.tla       *)
(* checks what one entry resolves to.                                       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Providers,
    \* The entries a file can hold for one provider; "none" is no entry.
    Entries,
    MainEfforts,
    \* Whether the profile can become unreadable and be repaired.
    Faults,
    \* The entry a project or workspace entry sets for every provider.
    Loud,
    \* How many saves of other settings to explore.
    MaxSaves,
    \* Whether steers, main requests, the main effort, and the catalog take
    \* steps. Every check has them; the driver's graph of the settings files
    \* leaves them out, and FastTalkerRoute.tla's walk covers a steer's route.
    Steers,
    \* "design", "today" (fx before live steering), or a planted defect.
    Mode

\* What the profile's top level says about live steering.
Views == [exp : BOOLEAN, talker : [Providers -> Entries]]
Off == [exp |-> FALSE, talker |-> [p \in Providers |-> "none"]]
\* What a project or workspace entry can say: nothing, or the switch on and
\* `Loud` for every provider.
Overrides == {Off, [exp |-> TRUE, talker |-> [p \in Providers |-> Loud]]}

VARIABLES
    file,       \* the profile: its view, whether it parses, and other saves
    project,    \* what `.fx.json` says
    workspace,  \* what the profile's workspace entry says
    loaded,     \* what this launch uses
    launched,   \* ghost: the profile's view at the last launch
    edited,     \* ghost: the view the person last wrote
    provider,   \* the active provider
    mainEffort, \* the main effort the person set
    mainSent,   \* the main effort the last main request asked for and sent
    catalog,    \* whether the model catalog has arrived
    pending,    \* a steer waits for its route
    route       \* the last steer's route: none yet, v1, or the entry used

vars == <<file, project, workspace, loaded, launched, edited, provider,
          mainEffort, mainSent, catalog, pending, route>>

\* The view a launch reads from a profile: its top level, or every
\* experiment off when it does not parse.
NoRequest == [asked |-> "none", sent |-> "none"]
NoRoute == [kind |-> "none", provider |-> "none", entry |-> "none"]

ProfileView(f) == IF f.ok THEN f.view ELSE Off

TypeOK ==
    /\ file \in [view : Views, ok : BOOLEAN, saves : 0..MaxSaves]
    /\ project \in Overrides /\ workspace \in Overrides
    /\ loaded \in Views /\ launched \in Views /\ edited \in Views
    /\ provider \in Providers
    /\ mainEffort \in MainEfforts
    /\ mainSent \in [asked : MainEfforts \cup {"none"}, sent : MainEfforts \cup {"none"}]
    /\ catalog \in {"unread", "read"}
    /\ pending \in BOOLEAN
    /\ route \in [kind : {"none", "v1", "talker"}, provider : Providers \cup {"none"}, entry : Entries]

Init ==
    /\ file \in [view : Views, ok : {TRUE}, saves : {0}]
    /\ project \in Overrides
    /\ workspace \in Overrides
    /\ loaded = ProfileView(file)
    /\ launched = loaded
    /\ edited = file.view
    /\ provider \in Providers
    /\ mainEffort \in MainEfforts
    /\ mainSent = NoRequest
    /\ catalog = "unread"
    /\ pending = FALSE
    /\ route = NoRoute

\* A planted defect reads the edit at once, without a launch.
HotReload(f) == IF Mode = "hot-reload" THEN ProfileView(f) ELSE loaded

\* The person edits the profile's switch, or one provider's entry.
EditSwitch(b) ==
    /\ file' = [file EXCEPT !.view.exp = b]
    /\ edited' = file'.view
    /\ loaded' = HotReload(file')
    /\ UNCHANGED <<project, workspace, launched, provider, mainEffort, mainSent, catalog, pending, route>>

EditEntry(p, e) ==
    /\ file' = [file EXCEPT !.view.talker[p] = e]
    /\ edited' = file'.view
    /\ loaded' = HotReload(file')
    /\ UNCHANGED <<project, workspace, launched, provider, mainEffort, mainSent, catalog, pending, route>>

\* A project or workspace entry can say anything.
EditProject(v) ==
    /\ project' = v
    /\ UNCHANGED <<file, workspace, loaded, launched, edited, provider, mainEffort, mainSent, catalog, pending, route>>

EditWorkspace(v) ==
    /\ workspace' = v
    /\ UNCHANGED <<file, project, loaded, launched, edited, provider, mainEffort, mainSent, catalog, pending, route>>

\* fx saves another setting, such as `fx config set fast_mode true`.
SaveOther ==
    /\ file.ok
    /\ file.saves < MaxSaves
    /\ file' = [file EXCEPT
                  !.saves = @ + 1,
                  !.view.talker = IF Mode = "save-drops-talker" THEN [p \in Providers |-> "none"] ELSE @,
                  !.view.exp = IF Mode = "save-drops-switch" THEN FALSE ELSE @]
    /\ UNCHANGED <<project, workspace, loaded, launched, edited, provider, mainEffort, mainSent, catalog, pending, route>>

Corrupt ==
    /\ Faults /\ file.ok
    /\ file' = [file EXCEPT !.ok = FALSE]
    /\ UNCHANGED <<project, workspace, loaded, launched, edited, provider, mainEffort, mainSent, catalog, pending, route>>

Repair ==
    /\ Faults /\ ~file.ok
    /\ file' = [file EXCEPT !.ok = TRUE]
    /\ UNCHANGED <<project, workspace, loaded, launched, edited, provider, mainEffort, mainSent, catalog, pending, route>>

\* What a launch reads, with the planted defects that read other layers.
LaunchView ==
    LET own == ProfileView(file)
    IN CASE Mode = "workspace-wins" ->
              [own EXCEPT !.talker = [p \in Providers |->
                  IF workspace.talker[p] /= "none" THEN workspace.talker[p] ELSE own.talker[p]]]
         [] Mode = "project-switch" -> [own EXCEPT !.exp = own.exp \/ project.exp]
         [] OTHER -> own

Restart ==
    /\ loaded' = LaunchView
    /\ launched' = ProfileView(file)
    /\ catalog' = "unread"
    /\ pending' = FALSE
    /\ route' = NoRoute
    /\ mainSent' = NoRequest
    /\ UNCHANGED <<file, project, workspace, edited, provider, mainEffort>>

Switch(p) ==
    /\ provider' = p
    /\ UNCHANGED <<file, project, workspace, loaded, launched, edited, mainEffort, mainSent, catalog, pending, route>>

SetMainEffort(e) ==
    /\ mainEffort' = e
    /\ UNCHANGED <<file, project, workspace, loaded, launched, edited, provider, mainSent, catalog, pending, route>>

\* A main request: a planted defect sends another effort with it, as if the
\* Talker's effort had replaced the main one.
MainRequest ==
    /\ mainSent' = [asked |-> mainEffort,
                    sent |-> IF Mode = "talker-sets-main" /\ loaded.exp
                             THEN CHOOSE e \in MainEfforts : e /= mainEffort
                             ELSE mainEffort]
    /\ UNCHANGED <<file, project, workspace, loaded, launched, edited, provider, mainEffort, catalog, pending, route>>

CatalogArrives ==
    /\ catalog = "unread"
    /\ catalog' = "read"
    /\ UNCHANGED <<file, project, workspace, loaded, launched, edited, provider, mainEffort, mainSent, pending, route>>

Type ==
    /\ ~pending
    /\ pending' = TRUE
    /\ UNCHANGED <<file, project, workspace, loaded, launched, edited, provider, mainEffort, mainSent, catalog, route>>

\* The entry a steer uses, with the planted defect that reads another
\* provider's entry.
EntryFor(p) ==
    IF Mode = "other-provider" /\ loaded.talker[p] = "none"
    THEN LET set == {q \in Providers : loaded.talker[q] /= "none"}
         IN IF set = {} THEN "none" ELSE loaded.talker[CHOOSE q \in set : TRUE]
    ELSE loaded.talker[p]

Resolve ==
    /\ pending
    /\ ~(Mode = "wait-for-catalog" /\ catalog = "unread")
    /\ pending' = FALSE
    /\ route' = IF loaded.exp /\ Mode /= "today"
                THEN [kind |-> "talker", provider |-> provider, entry |-> EntryFor(provider)]
                ELSE [NoRoute EXCEPT !.kind = "v1"]
    /\ UNCHANGED <<file, project, workspace, loaded, launched, edited, provider, mainEffort, mainSent, catalog>>

Next ==
    \/ \E b \in BOOLEAN : EditSwitch(b)
    \/ \E p \in Providers, e \in Entries : EditEntry(p, e)
    \/ \E v \in Overrides : EditProject(v) \/ EditWorkspace(v)
    \/ SaveOther \/ Corrupt \/ Repair \/ Restart
    \/ \E p \in Providers : Switch(p)
    \/ Steers /\ \E e \in MainEfforts : SetMainEffort(e)
    \/ Steers /\ (MainRequest \/ CatalogArrives \/ Type \/ Resolve)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Only the personal switch at launch selects v2, and with it off every
\* steer stays v1.
V1WhenOff == route.kind = "talker" => loaded.exp

\* With the switch on at launch, a steer gets a Fast Talker route.
HonorsSwitch == (route.kind /= "none" /\ loaded.exp) => route.kind = "talker"

\* A launch uses the profile's top level as it read it then: never the
\* project, a workspace entry, or a later edit.
ProfileOnlyAtLaunch == loaded = launched

\* A steer uses the active provider's own entry.
ActiveProviderEntry ==
    route.kind = "talker" => route.entry = loaded.talker[route.provider]

\* Saving another setting keeps what the person wrote.
SaveKeeps == file.view = edited

\* The main request sends its own effort.
MainOwnEffort == mainSent.sent = mainSent.asked

\* A steer never waits for the model catalog.
NoCatalogWait == pending => ENABLED Resolve
=============================================================================
