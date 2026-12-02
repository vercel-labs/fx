---------------------------- MODULE MCTurnEvents ----------------------------
(* TurnEvents for TLC: a turn whose loop emits each kind of event, with text *)
(* first and last, and one tool call that asks for permission. A config file *)
(* can't give Script a sequence, so the turn-events*.cfg configs take it from *)
(* here.                                                                     *)
EXTENDS TurnEvents

E(kind, call) == [k |-> kind, c |-> call]

MCScript == <<E("start", 0), E("text", 0), E("tool_start", 1), E("ask", 1),
              E("worker", 0), E("tool_end", 1), E("diff", 0), E("notice", 0),
              E("text", 0), E("end", 0)>>
=============================================================================
