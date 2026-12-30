------------------------------- MODULE ToolRows -------------------------------
(***************************************************************************)
(* The rows of one live tool group while a turn runs.                      *)
(*                                                                         *)
(* A model streams tool calls; core publishes each call to the transcript  *)
(* in several lifecycle events (src/core/agent/runtime/tool_presentation.zig*)
(* `ProvisionalToolStatuses.publishWithOrder`): the start, which writes the *)
(* tool's name (`createToolActivity`), the pending label, the call's facts *)
(* once its arguments name what it does, the label that names it, then its *)
(* run and its end. The screen projects the group's rows from what the     *)
(* store holds (src/ui/transcript/tool_group_projection.zig                *)
(* `collectStoryRows`) and can paint between any two events.               *)
(*                                                                         *)
(* On a full screen a new row scrolls the screen up, and the terminal      *)
(* cannot scroll back down. A group that shows fewer lines than a frame    *)
(* already painted leaves a blank line above the activity line. So while  *)
(* the turn runs, a group's lines must never shrink (LinesNeverShrink).    *)
(*                                                                         *)
(* Keys[c] is the row call c ends on: every "skill" read shares one row,   *)
(* and calls with the same command key share one row. A repeat key, such   *)
(* as "open1" for opens of one tool, is a row that is not shared by the    *)
(* call's identity but folds into the first identical row once both run   *)
(* and read the same (`joinRepeatedRows`); until then each has its own.    *)
(*                                                                         *)
(* A frame that paints a call on a row of its own marks it shown           *)
(* (`commitCompactToolRow` in src/ui/transcript/runtime.zig). Designs "a"  *)
(* and "b" keep such a row in place while the turn runs, so it folds only  *)
(* once the turn ends; origin/main folds it at once.                       *)
(*                                                                         *)
(* Design = "current" is origin/main: a call's row comes from the words of *)
(* its line, a call whose line does not name its target yet gets a row of *)
(* its own unless a per-tool rule keeps it on a row of its kind, and that  *)
(* rule reads only the pending label.                                      *)
(* Design = "a": core works out the row key and sends it with the label in *)
(* one event, so the label never lags the call's facts.                    *)
(* Design = "b": core sends the facts it knows (the target and the toolbox *)
(* entry) with the call, the projection works out the row from those facts *)
(* alone, and a call whose facts do not settle its row yet has no row: the *)
(* group says nothing of it until they do, not even in its header, and a   *)
(* group with no row shows nothing (`writeGroupBlock`).                    *)
(* Mutant plants one bug in design "b": "unsettled_row" gives a call whose  *)
(* facts are not known a row of its own, "first_row" does so only before   *)
(* the group has a row, and "fold_painted" folds a painted repeat.         *)
(*                                                                         *)
(* Class "ideal" paints only when no label lags its call; "nonideal" paints*)
(* between any two events and lets a call start before the one before it  *)
(* has its facts.                                                          *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
  Design,     \* "current" | "a" | "b"
  Mutant,     \* "none" | "unsettled_row" | "first_row" | "fold_painted"
  Keys,       \* the row key each call ends on, in stream order
  Fails,      \* the calls that end in failure
  Class,      \* "ideal" | "nonideal"
  EarlyStart  \* BOOLEAN: whether a settled command may run once the next call starts

\* Call lists the configs pick with `Keys <- ...`.
\* Skill reads before and after a command, as in the reported group.
SkillsAroundCommand == <<"skill", "cmd1", "skill", "skill">>
\* A repeated command and skill reads, one of which fails.
Mixed == <<"skill", "cmd1", "skill", "cmd1">>
\* Two calls that end on one row.
Twin == <<"cmd1", "cmd1">>
\* Two opens of one tool around a command: repeats.
RepeatOpens == <<"open1", "cmd1", "open1">>

RepeatKeys == {"open1"}

ASSUME Design \in {"current", "a", "b"}
ASSUME Mutant \in {"none", "unsettled_row", "first_row", "fold_painted"}
ASSUME Class \in {"ideal", "nonideal"}
ASSUME EarlyStart \in BOOLEAN

N == Len(Keys)
Calls == 1..N
ASSUME Fails \subseteq Calls

VARIABLES
  stage,    \* 0 not started, 1 started, 2 facts known, 3 running, 4 ended
  label,    \* the line the store holds: "none", "start" (the tool's name),
            \* "pending" (the pending label), "named" (names the target)
  outcome,  \* "none" | "ok" | "fail"
  painted,  \* the lines the last frame showed
  pinned,   \* the calls a frame painted on a row of their own
  over      \* the turn ended

vars == <<stage, label, outcome, painted, pinned, over>>

Kind(k) ==
  IF k = "skill" THEN "skill"
  ELSE IF k \in RepeatKeys THEN "open"
  ELSE "command"

Started(c) == stage[c] >= 1

\* The projection knows the row of call c.
Known(c) ==
  IF Design = "current" THEN label[c] = "named"
  ELSE stage[c] >= 2

\* A known row of the same kind as call c already shows.
KindShows(c) ==
  \E d \in Calls \ {c} : Started(d) /\ Known(d) /\ outcome[d] # "fail" /\ Kind(Keys[d]) = Kind(Keys[c])

AnyKnownRow == \E d \in Calls : Started(d) /\ Known(d)

\* A started call the projection does not show on a row.
Hidden(c) ==
  /\ Started(c)
  /\ outcome[c] # "fail"
  /\ ~Known(c)
  \* origin/main keeps a call on a row of its kind only while its line is
  \* the pending label and its arguments have not come (`preparingRow`
  \* returns early once `storyHasArgs`).
  /\ CASE Design = "current" -> label[c] = "pending" /\ stage[c] = 1 /\ Kind(Keys[c]) # "open" /\ KindShows(c)
       [] Mutant = "unsettled_row" -> FALSE
       [] Mutant = "first_row" -> AnyKnownRow
       [] OTHER -> TRUE

\* The earlier calls with c's repeat key that run and read as c will.
Repeated(c) ==
  {d \in Calls : d < c /\ Keys[d] = Keys[c] /\ stage[d] >= 3 /\ outcome[d] # "fail"}

\* Call c's own row was painted and stays while the turn runs.
Stays(c) ==
  /\ c \in pinned
  /\ ~over
  /\ Design # "current"
  /\ Mutant # "fold_painted"

\* A repeat folds into the first identical row once it runs, unless it stays.
Folds(c) == stage[c] >= 3 /\ Repeated(c) # {} /\ ~Stays(c)

\* The row a shown call is on: a failed call keeps a row of its own at its
\* place, a known call joins its key's row or, for a repeat, its own row
\* until it folds, and any other call shows alone.
RowOf(c) ==
  IF outcome[c] = "fail" THEN <<"own", c>>
  ELSE IF ~Known(c) THEN <<"own", c>>
  ELSE IF Keys[c] \notin RepeatKeys THEN <<"key", Keys[c]>>
  ELSE IF Folds(c) THEN <<"own", CHOOSE d \in Repeated(c) : \A e \in Repeated(c) : d <= e>>
  ELSE <<"own", c>>

Shown == {d \in Calls : Started(d) /\ ~Hidden(d)}

Rows == {RowOf(c) : c \in Shown}

\* The calls the next frame paints on a row of their own.
NewPins == {c \in Shown : RowOf(c) = <<"own", c>>} \ pinned

\* The group's rows. The screen shows no line for a group with no row, the
\* row alone for one row, and a header above two or more, so its lines
\* shrink exactly when its rows do.
Lines == Cardinality(Rows)

\* No label lags what its call's facts say.
Settled == \A c \in Calls : label[c] # "start" /\ (stage[c] >= 2 => label[c] = "named")

StreamDone == \A c \in Calls : stage[c] >= 2

Init ==
  /\ stage = [c \in Calls |-> 0]
  /\ label = [c \in Calls |-> "none"]
  /\ outcome = [c \in Calls |-> "none"]
  /\ painted = 0
  /\ pinned = {}
  /\ over = FALSE

\* The provider starts call c. Calls stream in order: in "ideal" each starts
\* once the one before it has its facts, in "nonideal" once it started.
Start(c) ==
  /\ stage[c] = 0
  /\ IF c = 1 THEN TRUE ELSE stage[c - 1] >= (IF Class = "nonideal" THEN 1 ELSE 2)
  /\ stage' = [stage EXCEPT ![c] = 1]
  /\ label' = [label EXCEPT ![c] = IF Design = "a" THEN "pending" ELSE "start"]
  /\ UNCHANGED <<outcome, painted, pinned, over>>

\* The pending label replaces the tool's name: the progress event that
\* follows the start.
Pending(c) ==
  /\ Design # "a"
  /\ label[c] = "start"
  /\ label' = [label EXCEPT ![c] = "pending"]
  /\ UNCHANGED <<stage, outcome, painted, pinned, over>>

\* The call's arguments name what it does, and core sends its facts.
Facts(c) ==
  /\ stage[c] = 1
  /\ label[c] = "pending"
  /\ stage' = [stage EXCEPT ![c] = 2]
  /\ label' = IF Design = "a" THEN [label EXCEPT ![c] = "named"] ELSE label
  /\ UNCHANGED <<outcome, painted, pinned, over>>

\* The label that names the target: the progress event after the facts.
Named(c) ==
  /\ Design # "a"
  /\ stage[c] >= 2
  /\ label[c] = "pending"
  /\ label' = [label EXCEPT ![c] = "named"]
  /\ UNCHANGED <<stage, outcome, painted, pinned, over>>

\* Calls run once the stream ends, in any order; when EarlyStart is TRUE, a
\* settled command may also run once the next call has started.
Run(c) ==
  /\ stage[c] = 2
  /\ label[c] = "named"
  /\ StreamDone \/ (EarlyStart /\ c < N /\ stage[c + 1] >= 1 /\ Kind(Keys[c]) = "command")
  /\ stage' = [stage EXCEPT ![c] = 3]
  /\ UNCHANGED <<label, outcome, painted, pinned, over>>

End(c) ==
  /\ stage[c] = 3
  /\ stage' = [stage EXCEPT ![c] = 4]
  /\ outcome' = [outcome EXCEPT ![c] = IF c \in Fails THEN "fail" ELSE "ok"]
  /\ UNCHANGED <<label, painted, pinned, over>>

\* The screen paints the group, and marks the calls it shows alone.
Paint ==
  /\ ~over
  /\ Class = "ideal" => Settled
  /\ painted # Lines \/ NewPins # {}
  /\ painted' = Lines
  /\ pinned' = pinned \cup NewPins
  /\ UNCHANGED <<stage, label, outcome, over>>

Finish ==
  /\ ~over
  /\ \A c \in Calls : stage[c] = 4
  /\ over' = TRUE
  /\ UNCHANGED <<stage, label, outcome, painted, pinned>>

Next ==
  \/ \E c \in Calls : Start(c) \/ Pending(c) \/ Facts(c) \/ Named(c) \/ Run(c) \/ End(c)
  \/ Paint
  \/ Finish

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK ==
  /\ stage \in [Calls -> 0..4]
  /\ label \in [Calls -> {"none", "start", "pending", "named"}]
  /\ outcome \in [Calls -> {"none", "ok", "fail"}]
  /\ painted \in 0..N
  /\ pinned \subseteq Calls
  /\ over \in BOOLEAN

\* While the turn runs, the group never shows fewer lines than a frame
\* already painted.
LinesNeverShrink == over \/ Lines >= painted

\* Every call shows once the turn ends.
EndShowsAll == over => \A c \in Calls : ~Hidden(c)
==============================================================================
