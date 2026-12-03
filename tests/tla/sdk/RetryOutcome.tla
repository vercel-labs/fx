---------------------------- MODULE RetryOutcome ----------------------------
(***************************************************************************)
(* How a retried prompt is answered, for one message id, in sdk/durable.js  *)
(* (`retryOutcome`, read by the send path). The log holds the id's input,   *)
(* its turn's start and end, and its failure. The answer is one of:         *)
(*   follow   the id's turn is waiting or running: attach, do not run it    *)
(*   fresh    the log never took the id: the retry is its first send         *)
(*   settled  the id's turn ended or failed, and its end or failure shows    *)
(*   unsure   the log says the turn ran, and nothing shows how it ended      *)
(* Each answer has its own rule, an invariant over the states. A planted     *)
(* bug that answers `unsure` as `fresh` (Mutant = TRUE) fails only          *)
(* UnsureRule; the other three rules still hold, which the -others config   *)
(* checks.                                                                  *)
(*                                                                          *)
(* A log entry for the id either stores its input (none to waiting), starts *)
(* its turn (waiting to open), ends it with an end on the UI stream (open   *)
(* to consumed, ended), fails it (waiting or open to consumed, failed), or  *)
(* crashes it (open to consumed with no end and no failure). A refused id   *)
(* can also be consumed with no end on the stream (waiting to consumed),     *)
(* which is the unsure case that a driver can write itself.                 *)
(***************************************************************************)
EXTENDS Naturals

CONSTANT Mutant   \* TRUE plants the bug that answers unsure as fresh

VARIABLES status, ended, failed

vars == <<status, ended, failed>>

Status == {"none", "waiting", "open", "consumed"}

Follow(s) == (s.status = "open" /\ ~s.failed) \/ s.status = "waiting"

Answer(s) ==
  IF Follow(s) THEN "follow"
  ELSE IF s.status = "none" THEN "fresh"
  ELSE IF s.ended \/ s.failed THEN "settled"
  ELSE IF Mutant THEN "fresh"
  ELSE "unsure"

TypeOK ==
  /\ status \in Status
  /\ ended \in BOOLEAN
  /\ failed \in BOOLEAN
  /\ failed => status \in {"open", "consumed"}
  /\ ended => status \in {"open", "consumed"}

\* The state the retry reads now, and each rule: the answer the code gives
\* for one kind of state.
Cur == [status |-> status, ended |-> ended, failed |-> failed]

FollowRule == Follow(Cur) => Answer(Cur) = "follow"

FreshRule == status = "none" => Answer(Cur) = "fresh"

SettledRule == ~Follow(Cur) /\ status # "none" /\ (ended \/ failed) => Answer(Cur) = "settled"

UnsureRule == ~Follow(Cur) /\ status # "none" /\ ~ended /\ ~failed => Answer(Cur) = "unsure"

Init ==
  /\ status = "none"
  /\ ended = FALSE
  /\ failed = FALSE

Store ==
  /\ status = "none"
  /\ status' = "waiting"
  /\ UNCHANGED <<ended, failed>>

Start ==
  /\ status = "waiting"
  /\ status' = "open"
  /\ UNCHANGED <<ended, failed>>

EndTurn ==
  /\ status = "open"
  /\ ~failed
  /\ status' = "consumed"
  /\ ended' = TRUE
  /\ UNCHANGED failed

Crash ==
  /\ status = "open"
  /\ ~failed
  /\ status' = "consumed"
  /\ UNCHANGED <<ended, failed>>

Fail ==
  /\ status \in {"waiting", "open"}
  /\ status' = "consumed"
  /\ failed' = TRUE
  /\ UNCHANGED ended

RefuseWithoutEnd ==
  /\ status = "waiting"
  /\ status' = "consumed"
  /\ UNCHANGED <<ended, failed>>

Next == Store \/ Start \/ EndTurn \/ Crash \/ Fail \/ RefuseWithoutEnd

Spec == Init /\ [][Next]_vars

\* A witness: an unsure state is reachable, so the rule is not vacuous.
NoUnsureState == ~(status = "consumed" /\ ~ended /\ ~failed)

=============================================================================
