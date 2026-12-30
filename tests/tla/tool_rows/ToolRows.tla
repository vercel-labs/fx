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
(* Keys[c] identifies call c's kind and target: every "skill" read shares  *)
(* one row, "subwait1" shares agent identity "sub1" with "sub1", and       *)
(* "cmd1" is a shell command. In Design = "current" and "a", a repeat key  *)
(* such as "open1" models the pre-c8ff74b807 `joinRepeatedRows` post-pass, *)
(* which folded identical rows into the first once both ran (stage >= 3).  *)
(* In Design = "b" (`collectStoryRows` in tool_group_projection.zig),      *)
(* `joinRepeatedRows` no longer exists: `open1` (`.open`) has `.single`    *)
(* identity (`rows.items[0..0]`) and never folds; shared-row kinds         *)
(* (`.skill`, `.subagent`, `.read`, `.search`, `.fetch`, `.edit`, `.mcp`,  *)
(* `.session`) join `rows.items` via `sharesStoryRow` once shown           *)
(* (stage >= 2 for long-body pending calls, stage >= 3 for short calls);   *)
(* and adjacent `.command`/`.reopened` join `rows.items[rows.items.len -|  *)
(* 1..]` unless `shown` (`Stays`).                                         *)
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
(* group with no row shows nothing (`writeGroupBlock`). Long-body calls    *)
(* (complete shell commands, and write/edit once their path is known,      *)
(* modeled by "command"; and subagent messages, "submsg") stay visible     *)
(* while pending (stage 2) until they run; incomplete shell calls stay     *)
(* hidden at stage 1 until `}`, and short calls ("skill", "open",          *)
(* "subwait", etc.) stay hidden until they run (stage 3). An unnamed       *)
(* subagent message (action = "message" known before its agent) shows      *)
(* "Setting up a subagent" only when `sub_seen` is "none", blocking later  *)
(* pending subagent messages until its agent arrives; any earlier started  *)
(* subagent call (including non-message calls such as "subwait1") advances *)
(* `sub_seen` so a later unnamed message cannot paint a separate row and   *)
(* collapse into it once its agent arrives.                                *)
(* Mutant plants one bug in design "b": "unsettled_row" gives a call whose *)
(* facts are not known a row of its own, "first_row" does so only before   *)
(* the group has a row, "fold_painted" drops the `shown` (`Stays`) guard   *)
(* on adjacent `.command` folding, "unnamed_subagent" drops the `sub_seen` *)
(* guard, "subwait_ignored" omits non-message subagent calls from          *)
(* `sub_seen`, and "pending_short_shown" shows a short call at stage 2     *)
(* before it runs.                                                         *)
(*                                                                         *)
(* Class "ideal" paints only when no label lags its call; "nonideal" paints*)
(* between any two events and lets a call start before the one before it  *)
(* has its facts.                                                          *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
  Design,  \* "current" | "a" | "b"
  Mutant,  \* "none" | "unsettled_row" | "first_row" | "fold_painted"
           \* | "unnamed_subagent" | "subwait_ignored" | "pending_short_shown"
  Keys,    \* the row key each call ends on, in stream order
  Fails,   \* the calls that end in failure
  Class    \* "ideal" | "nonideal"

\* Call lists the configs pick with `Keys <- ...`.
\* Skill reads before and after a command, as in the reported group.
SkillsAroundCommand == <<"skill", "cmd1", "skill", "skill">>
\* A repeated command and skill reads, one of which fails.
Mixed == <<"skill", "cmd1", "skill", "cmd1">>
\* Two calls that end on one row.
Twin == <<"cmd1", "cmd1">>
\* Two opens of one tool around a command: repeats.
RepeatOpens == <<"open1", "cmd1", "open1">>
\* Two subagent messages to the same agent.
SubTwin == <<"sub1", "sub1">>
\* Subagent messages across two agents, two sharing one agent.
SubMessages == <<"sub1", "sub2", "sub1">>
\* Named non-message subagent call (e.g. wait) followed by a message to it.
SubWaitThenMsg == <<"subwait1", "sub1">>

RepeatKeys == {"open1"}
SubKeys == {"sub1", "sub2"}
SubWaitKeys == {"subwait1"}

ASSUME Design \in {"current", "a", "b"}
ASSUME Mutant \in {"none", "unsettled_row", "first_row", "fold_painted", "unnamed_subagent", "subwait_ignored", "pending_short_shown"}
ASSUME Class \in {"ideal", "nonideal"}

N == Len(Keys)
Calls == 1..N
ASSUME Fails \subseteq Calls

VARIABLES
  stage,      \* 0 not started, 1 started, 2 facts known, 3 running, 4 ended
  sub_action, \* TRUE once a subagent message's action = "message" is known
  label,      \* the line the store holds: "none", "start" (the tool's name),
              \* "pending" (the pending label), "named" (names the target)
  outcome,    \* "none" | "ok" | "fail"
  painted,    \* the lines the last frame showed
  pinned,     \* the calls a frame painted on a row of their own
  over        \* the turn ended

vars == <<stage, sub_action, label, outcome, painted, pinned, over>>

Kind(k) ==
  IF k = "skill" THEN "skill"
  ELSE IF k \in RepeatKeys THEN "open"
  ELSE IF k \in SubKeys THEN "submsg"
  ELSE IF k \in SubWaitKeys THEN "subwait"
  ELSE "command"

\* Shared identity key: a named subagent wait targets the same agent row as a
\* message to that agent (`storyIdentity` / `liveTargetIdentity`).
RowKey(k) == IF k = "subwait1" THEN "sub1" ELSE k

\* Long-body calls (complete shell, settled write/edit, and subagent messages)
\* show while pending at stage 2; short calls (skill, open, subwait, read, ...)
\* wait until they run at stage 3.
IsLong(k) == Kind(k) \in {"command", "submsg"}

IsSubMsg(c) == Kind(Keys[c]) = "submsg"
IsSub(k) == Kind(k) \in {"submsg", "subwait"}

\* A subagent message whose action = "message" arrived before its agent name.
UnnamedSub(c) == IsSubMsg(c) /\ stage[c] = 1 /\ sub_action[c]

Started(c) == stage[c] >= 1

\* The projection knows the row of call c.
Known(c) ==
  IF Design = "current" THEN label[c] = "named"
  ELSE stage[c] >= 2

\* A known row of the same kind as call c already shows.
KindShows(c) ==
  \E d \in Calls \ {c} : Started(d) /\ Known(d) /\ outcome[d] # "fail" /\ Kind(Keys[d]) = Kind(Keys[c])

AnyKnownRow == \E d \in Calls : Started(d) /\ Known(d)

\* Earlier started subagent calls (messages and non-message calls such as
\* named waits, including ones still awaiting action, so a later subagent
\* message cannot paint an unnamed row and then collapse into an earlier row).
EarlierSub(c) ==
  {d \in Calls :
    /\ d < c
    /\ Started(d)
    /\ IF Mutant = "subwait_ignored" THEN IsSubMsg(d) ELSE IsSub(Keys[d])}

\* Single-pass sub_seen state before visiting call c: "none" until an earlier
\* started subagent call appears, "unnamed" while the first one has no agent
\* yet (blocking later pending subagent messages), and "named" once it does.
SubSeen(c) ==
  IF EarlierSub(c) = {} THEN "none"
  ELSE LET first == CHOOSE d \in EarlierSub(c) : \A e \in EarlierSub(c) : d <= e
       IN IF Known(first) THEN "named" ELSE "unnamed"

\* A started call the projection does not show on a row.
Hidden(c) ==
  /\ Started(c)
  /\ outcome[c] # "fail"
  \* origin/main keeps a call on a row of its kind only while its line is
  \* the pending label and its arguments have not come (`preparingRow`
  \* returns early once `storyHasArgs`).
  /\ CASE Design = "current" ->
            ~Known(c) /\ label[c] = "pending" /\ stage[c] = 1 /\ Kind(Keys[c]) # "open" /\ KindShows(c)
       [] Design = "a" ->
            ~Known(c)
       [] Design = "b" /\ ~Known(c) ->
            IF Mutant = "unsettled_row" THEN FALSE
            ELSE IF Mutant = "first_row" THEN AnyKnownRow
            ELSE IF UnnamedSub(c) THEN Mutant # "unnamed_subagent" /\ SubSeen(c) # "none"
            ELSE TRUE
       [] OTHER ->
            /\ stage[c] < 3
            /\ \/ ~IsLong(Keys[c]) /\ Mutant # "pending_short_shown"
               \/ IsSubMsg(c) /\ Mutant # "unnamed_subagent" /\ SubSeen(c) = "unnamed"

\* Pre-c8ff74b807 `joinRepeatedRows` (modeled for Design = "current" and "a"):
\* earlier non-failed calls with c's repeat key that run (stage >= 3).
Repeated(c) ==
  {d \in Calls : d < c /\ Keys[d] = Keys[c] /\ stage[d] >= 3 /\ outcome[d] # "fail"}

\* Call c's own row was painted and stays while the turn runs.
Stays(c) ==
  /\ c \in pinned
  /\ ~over
  /\ Design # "current"
  /\ Mutant # "fold_painted"

\* A legacy repeat folds into the first identical row once both run, unless it
\* stays. Unused in Design = "b", where `open1` is `.single` and never folds.
Folds(c) == stage[c] >= 3 /\ Repeated(c) # {} /\ ~Stays(c)

\* Whether command call c joins the immediately preceding row `prev[Len(prev)]`
\* in Design = "b" (`collectStoryRows`: `.command, .reopened => if (shown)
\* rows.items[0..0] else rows.items[rows.items.len -| 1..]`, matched via
\* `sharesStoryRow`).
JoinsPrevCmd(c, prev) ==
  IF Kind(Keys[c]) = "command" /\ ~Stays(c) /\ Len(prev) > 0
  THEN prev[Len(prev)][1] = "own"
       /\ LET last == prev[Len(prev)][2]
          IN outcome[last] # "fail" /\ Known(last) /\ Keys[last] = Keys[c]
  ELSE FALSE

\* The row a shown call is on given the sequence `prev` of earlier rows:
\* a failed or unsettled call keeps a row of its own; in Design = "b",
\* `.open` (`open1`) is `.single` (`rows.items[0..0]`) and never folds,
\* `.command` joins only the immediately preceding matching command row unless
\* `Stays(c)`, and shared-row kinds join `<<"key", RowKey(Keys[c])>>` via
\* `sharesStoryRow`. Designs "current" and "a" retain the legacy repeat pass.
RowFor(c, prev) ==
  IF outcome[c] = "fail" THEN <<"own", c>>
  ELSE IF ~Known(c) THEN <<"own", c>>
  ELSE IF Design = "b" THEN
    IF Keys[c] \in RepeatKeys THEN <<"own", c>>
    ELSE IF JoinsPrevCmd(c, prev) THEN prev[Len(prev)]
    ELSE IF Kind(Keys[c]) = "command" THEN <<"own", c>>
    ELSE <<"key", RowKey(Keys[c])>>
  ELSE IF Keys[c] \notin RepeatKeys THEN <<"key", RowKey(Keys[c])>>
  ELSE IF Folds(c) THEN <<"own", CHOOSE d \in Repeated(c) : \A e \in Repeated(c) : d <= e>>
  ELSE <<"own", c>>

Shown == {d \in Calls : Started(d) /\ ~Hidden(d)}

RECURSIVE RowsUpTo(_)
RowsUpTo(k) ==
  IF k = 0 THEN << >>
  ELSE LET prev == RowsUpTo(k - 1)
       IN IF k \notin Shown THEN prev
          ELSE LET r == RowFor(k, prev)
               IN IF \E j \in 1..Len(prev) : prev[j] = r THEN prev
                  ELSE Append(prev, r)

RowOf(c) == RowFor(c, RowsUpTo(c - 1))

Rows == {RowOf(c) : c \in Shown}

\* The calls the next frame paints on a row of their own.
NewPins == {c \in Shown : RowOf(c) = <<"own", c>>} \ pinned

\* The group's rows. The screen shows no line for a group with no row, the
\* row alone for one row, and a header above two or more, so its lines
\* shrink exactly when its rows do.
Lines == Cardinality(Rows)

\* No label lags what its call's facts say.
Settled == \A c \in Calls : label[c] # "start" /\ (stage[c] >= 2 => label[c] = "named")

\* Every started call has its facts (a streamed step is complete; a later step
\* in the same presentation group may start once that step finishes running).
StepDone == \A c \in Calls : Started(c) => stage[c] >= 2

Init ==
  /\ stage = [c \in Calls |-> 0]
  /\ sub_action = [c \in Calls |-> FALSE]
  /\ label = [c \in Calls |-> "none"]
  /\ outcome = [c \in Calls |-> "none"]
  /\ painted = 0
  /\ pinned = {}
  /\ over = FALSE

\* The provider starts call c. Within a step, calls stream in order: in "ideal"
\* each starts once the one before it has its facts, in "nonideal" once it
\* started. If an earlier call already ran, all earlier calls must have ended
\* before a new step starts in the same presentation group.
Start(c) ==
  /\ stage[c] = 0
  /\ IF c = 1 THEN TRUE ELSE stage[c - 1] >= (IF Class = "nonideal" THEN 1 ELSE 2)
  /\ (\E d \in 1..(c - 1) : stage[d] >= 3) => (\A d \in 1..(c - 1) : stage[d] = 4)
  /\ stage' = [stage EXCEPT ![c] = 1]
  /\ label' = [label EXCEPT ![c] = IF Design = "a" THEN "pending" ELSE "start"]
  /\ UNCHANGED <<sub_action, outcome, painted, pinned, over>>

\* The pending label replaces the tool's name: the progress event that
\* follows the start.
Pending(c) ==
  /\ Design # "a"
  /\ label[c] = "start"
  /\ label' = [label EXCEPT ![c] = "pending"]
  /\ UNCHANGED <<stage, sub_action, outcome, painted, pinned, over>>

\* A subagent message's action = "message" arrives before its agent name.
SubAction(c) ==
  /\ IsSubMsg(c)
  /\ stage[c] = 1
  /\ label[c] = "pending"
  /\ ~sub_action[c]
  /\ sub_action' = [sub_action EXCEPT ![c] = TRUE]
  /\ UNCHANGED <<stage, label, outcome, painted, pinned, over>>

\* The call's arguments name what it does, and core sends its facts.
Facts(c) ==
  /\ stage[c] = 1
  /\ label[c] = "pending"
  /\ stage' = [stage EXCEPT ![c] = 2]
  /\ sub_action' = IF IsSubMsg(c) THEN [sub_action EXCEPT ![c] = TRUE] ELSE sub_action
  /\ label' = IF Design = "a" THEN [label EXCEPT ![c] = "named"] ELSE label
  /\ UNCHANGED <<outcome, painted, pinned, over>>

\* The label that names the target: the progress event after the facts.
Named(c) ==
  /\ Design # "a"
  /\ stage[c] >= 2
  /\ label[c] = "pending"
  /\ label' = [label EXCEPT ![c] = "named"]
  /\ UNCHANGED <<stage, sub_action, outcome, painted, pinned, over>>

\* Calls run once their step's stream ends, in any order.
Run(c) ==
  /\ stage[c] = 2
  /\ label[c] = "named"
  /\ StepDone
  /\ stage' = [stage EXCEPT ![c] = 3]
  /\ UNCHANGED <<sub_action, label, outcome, painted, pinned, over>>

End(c) ==
  /\ stage[c] = 3
  /\ stage' = [stage EXCEPT ![c] = 4]
  /\ outcome' = [outcome EXCEPT ![c] = IF c \in Fails THEN "fail" ELSE "ok"]
  /\ UNCHANGED <<sub_action, label, painted, pinned, over>>

\* The screen paints the group, and marks the calls it shows alone.
Paint ==
  /\ ~over
  /\ Class = "ideal" => Settled
  /\ painted # Lines \/ NewPins # {}
  /\ painted' = Lines
  /\ pinned' = pinned \cup NewPins
  /\ UNCHANGED <<stage, sub_action, label, outcome, over>>

Finish ==
  /\ ~over
  /\ \A c \in Calls : stage[c] = 4
  /\ over' = TRUE
  /\ UNCHANGED <<stage, sub_action, label, outcome, painted, pinned>>

Next ==
  \/ \E c \in Calls : Start(c) \/ Pending(c) \/ SubAction(c) \/ Facts(c) \/ Named(c) \/ Run(c) \/ End(c)
  \/ Paint
  \/ Finish

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK ==
  /\ stage \in [Calls -> 0..4]
  /\ sub_action \in [Calls -> BOOLEAN]
  /\ label \in [Calls -> {"none", "start", "pending", "named"}]
  /\ outcome \in [Calls -> {"none", "ok", "fail"}]
  /\ painted \in 0..N
  /\ pinned \subseteq Calls
  /\ over \in BOOLEAN

\* While the turn runs, the group never shows fewer lines than a frame
\* already painted.
LinesNeverShrink == over \/ Lines >= painted

\* No started short call shows before it runs (while it has no outcome).
NoPendingShortShown ==
  \A c \in Calls : (Started(c) /\ ~IsLong(Keys[c]) /\ stage[c] < 3 /\ outcome[c] = "none") => Hidden(c)

\* Every call shows once the turn ends.
EndShowsAll == over => \A c \in Calls : ~Hidden(c)
==============================================================================
