---------------------------- MODULE ImitatedTurn ----------------------------
(***************************************************************************)
(* What one fx turn does after a reply that went on past its end with the  *)
(* next message, as if fx had sent it. The decision is in                  *)
(* src/core/agent/runtime/imitated_turn.zig, the loop in                   *)
(* src/core/agent/runtime/orchestrator.zig.                                *)
(*                                                                         *)
(* fx removes that part, runs no call of the reply, and tells the model in *)
(* the same turn, so the turn goes on without a person. Two notes in a row *)
(* are the most: the third such reply in a row ends the turn with the text *)
(* the model wrote itself. A reply without an imitated part starts the     *)
(* count again.                                                            *)
(*                                                                         *)
(* A reply is one of:                                                      *)
(*   "tool"           a reply with a tool call, which fx runs              *)
(*   "text"           a final answer                                       *)
(*   "imitated"       its own text, or none, then an imitated message      *)
(*   "imitated_tool"  the same, with a tool call because of it             *)
(* Each request carries "prompt", "tools", or "note".                      *)
(*                                                                         *)
(* limit is the step limit (FX_MAX_AGENT_STEPS), 0 for none. Bug plants    *)
(* one defect; check.sh names the rule that must catch each, and           *)
(* Bug = "today" is fx before the change.                                  *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Limits, MaxRequests, Bug

Kinds == {"tool", "text", "imitated", "imitated_tool"}
Imitated == {"imitated", "imitated_tool"}
\* imitated_turn.max_notes_in_a_row
MaxNotes == 2

VARIABLES
    phase,    \* "waiting" for a reply, or "done"
    limit,    \* the turn's step limit, 0 for none
    in_a_row, \* imitating replies in a row
    sent,     \* what each request carried, in order
    replies,  \* each reply, in order; replies[i] answers sent[i]
    ran,      \* the replies whose tool calls ran
    outcome   \* how the turn ended

vars == <<phase, limit, in_a_row, sent, replies, ran, outcome>>

Init ==
    /\ phase = "waiting"
    /\ limit \in Limits
    /\ in_a_row = 0
    /\ sent = <<"prompt">>
    /\ replies = <<>>
    /\ ran = {}
    /\ outcome = "none"

\* fx may send request n + 1.
Allows(n) == limit = 0 \/ n < limit

Continue(carry) == sent' = Append(sent, carry) /\ phase' = "waiting" /\ UNCHANGED outcome
Finish(o) == phase' = "done" /\ outcome' = o /\ UNCHANGED sent

RunTools ==
    /\ ran' = ran \cup {Len(sent)}
    /\ IF Allows(Len(sent)) THEN Continue("tools") ELSE Finish("step_limit")

CanNote ==
    /\ in_a_row < MaxNotes \/ Bug = "no_cap"
    /\ Allows(Len(sent)) \/ Bug = "ignore_limit"

ImitatedReply(k) ==
    IF k = "imitated_tool" /\ Bug \in {"run_call", "today"}
      THEN in_a_row' = in_a_row + 1 /\ RunTools
      ELSE /\ in_a_row' = in_a_row + 1
           /\ UNCHANGED ran
           /\ IF CanNote /\ Bug # "today" THEN Continue("note") ELSE Finish("answered")

Reply(k) ==
    /\ phase = "waiting"
    /\ replies' = Append(replies, k)
    /\ UNCHANGED limit
    /\ IF k \in Imitated THEN ImitatedReply(k)
       ELSE /\ in_a_row' = IF Bug = "no_reset" THEN in_a_row ELSE 0
            /\ IF k = "tool" THEN RunTools ELSE Finish("answered") /\ UNCHANGED ran

Next == (\E k \in Kinds : Reply(k)) \/ (phase = "done" /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

Bounded == Len(sent) <= MaxRequests

-----------------------------------------------------------------------------

TypeOK ==
    /\ phase \in {"waiting", "done"}
    /\ limit \in Limits
    /\ in_a_row \in Nat
    /\ sent \in Seq({"prompt", "tools", "note"})
    /\ replies \in Seq(Kinds)
    /\ ran \subseteq 1..Len(replies)
    /\ outcome \in {"none", "answered", "step_limit"}

\* A call that a made-up message led to never runs.
ImitatedCallNeverRuns == \A i \in ran : replies[i] \notin Imitated

\* The first reply i in a row of imitating replies, or the second, when a step
\* is left.
Healable(i) ==
    /\ replies[i] \in Imitated
    /\ limit = 0 \/ i < limit
    /\ i <= MaxNotes \/ \E j \in (i - MaxNotes)..(i - 1) : replies[j] \notin Imitated

\* The turn goes on by itself after each of those.
GoesOnByItself == \A i \in 1..Len(replies) : Healable(i) => (Len(sent) > i /\ sent[i + 1] = "note")

\* Never three notes in a row.
EndsAfterThird == \A i \in 1..(Len(sent) - 2) : \E j \in i..(i + 2) : sent[j] # "note"

\* The turn never sends more requests than its step limit.
StepsBounded == limit # 0 => Len(sent) <= limit
=============================================================================
