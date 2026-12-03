---------------------------- MODULE DurableStops ----------------------------
(***************************************************************************)
(* The stop limits that sdk/durable.js's foldSessionLog applies to the open *)
(* turn. `stops` counts the stops the engine made under the open turn, each *)
(* a `stopped` entry in the log. The fold reports two states:               *)
(*   halted  the stops reached HarnessStops + CancelStops: the session runs  *)
(*           no more turns (`halted`, durable.js about line 510)             *)
(*   stuck   the stops reached HarnessStops but not the halt limit: the      *)
(*           turn cannot go on (`stuck`, about line 511)                     *)
(* A new turn starts at zero stops, so the stops of an ended turn never     *)
(* count against the one that starts after it.                              *)
(*                                                                          *)
(* A planted bug that moves `halted` one stop late (Mutant = TRUE) fails    *)
(* HaltedRule only; the StuckRule is stated from the limits, not from       *)
(* `halted`, so the -others config still holds under it.                    *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
  HarnessStops,  \* stops under one turn before it is stuck (maxHarnessStops)
  CancelStops,   \* more stops, while its cancel runs, before it is halted (maxCancelStops)
  MaxStops,      \* the model's bound on stops of one turn
  Mutant         \* TRUE moves the halted state one stop later

VARIABLES open, stops

vars == <<open, stops>>

HaltLimit == HarnessStops + CancelStops

\* What the fold reports for the open turn.
FoldHalted ==
  IF Mutant THEN open /\ stops >= HaltLimit + 1 ELSE open /\ stops >= HaltLimit

FoldStuck == open /\ stops >= HarnessStops /\ stops < HaltLimit

TypeOK ==
  /\ open \in BOOLEAN
  /\ stops \in 0..MaxStops

\* The rules the fold must follow, each over the current state.
HaltedRule == FoldHalted = (open /\ stops >= HaltLimit)

StuckRule == FoldStuck = (open /\ stops >= HarnessStops /\ stops < HaltLimit)

Init ==
  /\ open = FALSE
  /\ stops = 0

Start ==
  /\ ~open
  /\ open' = TRUE
  /\ stops' = 0

Stop ==
  /\ open
  /\ stops < MaxStops
  /\ stops' = stops + 1
  /\ UNCHANGED open

End ==
  /\ open
  /\ open' = FALSE
  /\ UNCHANGED stops

Next == Start \/ Stop \/ End

Spec == Init /\ [][Next]_vars

\* A witness: a halted state is reachable, so the rule is not vacuous.
NoHalted == ~(open /\ stops >= HaltLimit)

\* A witness: a stuck state is reachable.
NoStuck == ~(open /\ stops >= HarnessStops /\ stops < HaltLimit)

=============================================================================
