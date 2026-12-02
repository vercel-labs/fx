----------------------------- MODULE TurnRules -----------------------------
(***************************************************************************)
(* The rules one turn's events keep, as a client of fx sees them. Each     *)
(* operator takes S, the events in the order the client got them: records *)
(* [k |-> kind, c |-> call], where c is the tool call or permission ask an *)
(* event belongs to, and 0 for the others.                                 *)
(*                                                                         *)
(* TurnEvents.tla states them over the events its front end showed, and    *)
(* TurnEventsRules.tla over one run of the real fx, which                  *)
(* tests/tla/drivers/agent_runtime/turn_events.ts records on each surface. *)
(***************************************************************************)
EXTENDS Naturals, Sequences

\* One prompt at a time per session: a turn starts only after the one
\* before it ended.
OneTurnAtATimeIn(S) ==
    \A a, b \in 1..Len(S) :
        (a < b /\ S[a].k = "start" /\ S[b].k = "start")
            => \E e \in a + 1..b - 1 : S[e].k = "end"

\* A turn ends once: each end closes a turn that started, and no second end
\* comes before the next turn starts.
EndsOnceIn(S) ==
    \A e \in 1..Len(S) :
        S[e].k = "end" =>
            /\ \E s \in 1..e - 1 : S[s].k = "start"
            /\ \A f \in e + 1..Len(S) :
                   S[f].k = "end" => \E s \in e + 1..f - 1 : S[s].k = "start"

\* A tool result follows its call: each tool_end comes after the tool_start
\* of the same call, and each call started gets its result before the turn
\* ends.
ResultAfterCallIn(S) ==
    /\ \A b \in 1..Len(S) :
           S[b].k = "tool_end" =>
               \E a \in 1..b - 1 : S[a].k = "tool_start" /\ S[a].c = S[b].c
    /\ \A a, e \in 1..Len(S) :
           (a < e /\ S[a].k = "tool_start" /\ S[e].k = "end")
               => \E b \in a + 1..e - 1 : S[b].k = "tool_end" /\ S[b].c = S[a].c

\* No event after the end: once a turn ended, only a new turn's start
\* comes next. A second end is EndsOnceIn's to catch.
NothingAfterEndIn(S) ==
    \A e, j \in 1..Len(S) :
        (e < j /\ S[e].k = "end" /\ S[j].k \notin {"start", "end"})
            => \E s \in e + 1..j - 1 : S[s].k = "start"
=============================================================================
