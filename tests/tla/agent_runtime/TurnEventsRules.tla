-------------------------- MODULE TurnEventsRules --------------------------
(***************************************************************************)
(* Checks one turn of the real fx against the rules of TurnRules.tla, one *)
(* observation at a time, before TurnEventsTrace.tla checks it against    *)
(* the whole model: a run that breaks a rule is rejected by that rule's    *)
(* name. TraceLog comes from the generated TurnEventsObs module; each      *)
(* observation is one event the client got, as a record [k, c].           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, TurnRules, TurnEventsObs

VARIABLE len

Seen == SubSeq(TraceLog, 1, len)

Init == len = 0
Next == len < Len(TraceLog) /\ len' = len + 1
Spec == Init /\ [][Next]_len

OneTurnAtATime == OneTurnAtATimeIn(Seen)
EndsOnce == EndsOnceIn(Seen)
ResultAfterCall == ResultAfterCallIn(Seen)
NothingAfterEnd == NothingAfterEndIn(Seen)
=============================================================================
