--------------------------- MODULE FastTalkerRoute ---------------------------
(***************************************************************************)
(* Which model and effort the Fast Talker of live steering v2 uses for one  *)
(* message (`src/core/config/fast_talker.zig` `resolve`).                   *)
(*                                                                         *)
(* Each initial state is one set of inputs: the active provider's           *)
(* `fast_talker` entry, the effort levels fx knows for each model, and the  *)
(* main effort. The catalog can arrive for a model before the message, and  *)
(* one step resolves the route. The rules:                                  *)
(*                                                                         *)
(*   - The model comes first: the entry's model, or the main model. An      *)
(*     entry model that is not a model id never runs; the host shows a      *)
(*     notice and posts the original message (the delivery fallback).       *)
(*   - The effort is resolved against the Talker model's own levels:        *)
(*     `auto` sends none; a listed name is sent; a name the model does not  *)
(*     list warns and falls back to the default; while fx has not read the  *)
(*     model's levels, a valid name is sent as written, as the main effort  *)
(*     is (`model_capabilities.effortVerdict` catalog_unread).              *)
(*   - The default is the lowest level by rank on the effort ladder,        *)
(*     `none` included, never the first one listed. With no ranked level,   *)
(*     or no levels known, the request names no effort.                     *)
(*   - The main effort never reaches the Talker.                            *)
(*   - Nothing waits for the model catalog.                                 *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    \* The planted defect, or "none".
    Bug

\* The ladder from least to most reasoning (model_capabilities.effort_ladder).
Ladder == <<"none", "minimal", "low", "medium", "high", "xhigh", "max">>
OnLadder == {Ladder[i] : i \in 1..Len(Ladder)}
Rank(name) == CHOOSE i \in 1..Len(Ladder) : Ladder[i] = name

\* The models a route can name: the main model and one override.
Models == {"main", "mini"}

\* What an entry's `model` says: nothing, a model id, or text that is no id.
ModelSettings == {"unset", "mini", "bad"}

\* What an entry's `effort` says. "bad" is not an effort name; "fast" is a
\* custom name off the ladder; "ultra" is a valid name no model lists.
EffortSettings == {"unset", "auto", "none", "minimal", "low", "high", "fast", "ultra", "bad"}
NamedEfforts == EffortSettings \ {"unset", "auto", "bad"}

\* What fx knows of one model's levels, in the provider's order. Listed
\* highest first on purpose, so the first listed is never the lowest.
Unread == [read |-> FALSE, list |-> <<>>]
Read(list) == [read |-> TRUE, list |-> list]
LevelStates == {Unread, Read(<<>>), Read(<<"high", "low", "minimal">>),
                Read(<<"high", "minimal", "none">>), Read(<<"fast", "deep">>)}

MainEfforts == {"auto", "high", "minimal"}

Listed(levels) == {levels.list[i] : i \in 1..Len(levels.list)}
Ranked(levels) == Listed(levels) \cap OnLadder

\* The lowest level by rank, or "omit" when the model lists none on the ladder.
Lowest(levels) ==
    IF Ranked(levels) = {} THEN "omit"
    ELSE CHOOSE l \in Ranked(levels) : \A k \in Ranked(levels) : Rank(l) <= Rank(k)

\* The first level the provider lists: a planted defect reads this.
FirstListed(levels) == IF levels.list = <<>> THEN "omit" ELSE levels.list[1]

NoRoute == [kind |-> "none", model |-> "none", effort |-> "omit", warning |-> "none"]

TalkerModel(entry) == IF entry.model = "unset" THEN "main" ELSE entry.model

\* The design's resolution, with the planted defects. `main` is the main
\* effort: the design never reads it.
Resolve(entry, levelsOf, main) ==
    IF entry.model = "bad" /\ Bug /= "bad-model-uses-main"
    THEN [NoRoute EXCEPT !.kind = "fallback"]
    ELSE
      LET model == IF entry.model = "bad" THEN "main" ELSE TalkerModel(entry)
          \* Model first: the levels are the Talker model's, not the main one's.
          levels == IF Bug = "effort-before-model" THEN levelsOf["main"] ELSE levelsOf[model]
          default == CASE Bug = "inherit-main" /\ main /= "auto" -> main
                       [] Bug = "first-listed" -> FirstListed(levels)
                       [] Bug = "unranked-first" /\ Ranked(levels) = {} -> FirstListed(levels)
                       [] OTHER -> Lowest(levels)
          explicit == entry.effort \in NamedEfforts
          unsupported == explicit /\ levels.read /\ entry.effort \notin Listed(levels)
          effort == CASE entry.effort = "auto" /\ Bug /= "auto-as-lowest" -> "omit"
                      [] explicit /\ ~unsupported -> entry.effort
                      [] OTHER -> default
          warning == CASE entry.effort = "bad" -> "invalid"
                       [] unsupported /\ Bug /= "unsupported-silent" -> "unsupported"
                       [] OTHER -> "none"
      IN [kind |-> "ready", model |-> model, effort |-> effort, warning |-> warning]

VARIABLES entry, levelsOf, main, route

vars == <<entry, levelsOf, main, route>>

TypeOK ==
    /\ entry \in [model : ModelSettings, effort : EffortSettings]
    /\ levelsOf \in [Models -> LevelStates]
    /\ main \in MainEfforts
    /\ route \in [kind : {"none", "ready", "fallback"}, model : Models \cup {"none"},
                  effort : EffortSettings \cup {"omit", "deep"},
                  warning : {"none", "unsupported", "invalid"}]

Init ==
    /\ entry \in [model : ModelSettings, effort : EffortSettings]
    /\ levelsOf \in [Models -> LevelStates]
    /\ main \in MainEfforts
    /\ route = NoRoute

\* A planted defect waits for the catalog: it resolves only once the Talker
\* model's levels are read.
Waits == Bug = "wait-for-catalog" /\ entry.model /= "bad" /\ ~levelsOf[TalkerModel(entry)].read

ResolveRoute ==
    /\ route = NoRoute
    /\ ~Waits
    /\ route' = Resolve(entry, levelsOf, main)
    /\ UNCHANGED <<entry, levelsOf, main>>

\* The catalog arrives for a model whose levels were unread.
ReadLevels(m, l) ==
    /\ route = NoRoute
    /\ ~levelsOf[m].read
    /\ l.read
    /\ levelsOf' = [levelsOf EXCEPT ![m] = l]
    /\ UNCHANGED <<entry, main, route>>

Next ==
    \/ ResolveRoute
    \/ \E m \in Models, l \in LevelStates : ReadLevels(m, l)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
Resolved == route /= NoRoute
Ready == route.kind = "ready"
TalkerLevels == levelsOf[route.model]

\* The model comes first: the entry's own, or the main model; an entry model
\* that is no model id only falls back, never runs another model.
ModelFirst ==
    Resolved =>
        IF entry.model = "bad" THEN route.kind = "fallback"
        ELSE route.kind = "ready" /\ route.model = TalkerModel(entry)

\* The effort is one the Talker model lists, none, or, while its levels are
\* unread, the name the person wrote.
EffortOfTalkerModel ==
    Ready =>
        \/ route.effort = "omit"
        \/ route.effort \in Listed(TalkerLevels)
        \/ ~TalkerLevels.read /\ route.effort = entry.effort

\* With no usable explicit name, the effort is the lowest by rank.
LowestByDefault ==
    (Ready /\ (entry.effort \in {"unset", "bad"} \/ route.warning = "unsupported"))
        => route.effort = Lowest(TalkerLevels)

\* A name the Talker model lists, or any valid name while its levels are
\* unread, is sent as written.
ExplicitHonored ==
    (Ready /\ entry.effort \in NamedEfforts
           /\ (~TalkerLevels.read \/ entry.effort \in Listed(TalkerLevels)))
        => route.effort = entry.effort /\ route.warning = "none"

AutoOmits ==
    (Ready /\ entry.effort = "auto") => route.effort = "omit" /\ route.warning = "none"

\* A valid name the model does not list warns.
UnsupportedWarns ==
    (Ready /\ entry.effort \in NamedEfforts /\ TalkerLevels.read
           /\ entry.effort \notin Listed(TalkerLevels))
        => route.warning = "unsupported"

\* A value that is no effort name warns.
InvalidWarns == (Ready /\ entry.effort = "bad") => route.warning = "invalid"

\* With no ranked level, fx never guesses one from the listed order.
NoUnrankedGuess ==
    (Ready /\ Ranked(TalkerLevels) = {} /\ entry.effort \in {"unset", "bad"})
        => route.effort = "omit"

\* The main effort never changes the route.
NeverInheritsMain ==
    Resolved => \A e \in MainEfforts : Resolve(entry, levelsOf, e) = route

\* A message never waits for the catalog to be resolved.
NoCatalogWait == ~Resolved => ENABLED ResolveRoute
=============================================================================
