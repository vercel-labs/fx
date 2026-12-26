--------------------------- MODULE TurnLifecycle ---------------------------
(***************************************************************************)
(* Step: L2 turn rules, close, crash and reopen repair.                   *)
(*                                                                         *)
(* A host may ask for any kind in any order. The manager appends only     *)
(* valid transitions and rejects the rest (InvalidTransition). close()   *)
(* interrupts an open turn before `closed`. open(.resume) interrupts a    *)
(* turn left open by a crash. Byte-level durability is SessionLog.tla's   *)
(* job; here a crash keeps the log exactly as written. Every interrupt    *)
(* reason (host: cancel, failed; manager: closed, crash) is one           *)
(* "interrupt": the turn rules do not depend on it (D21), except for a    *)
(* turn the person cancelled. A host marks it with `turn_cancelling`      *)
(* ("mark"), and an end the manager writes for it, at a close or a        *)
(* reopen, is a cancel, never a close or a crash (D108). `why` records    *)
(* who ended each "interrupt" line: the host, the manager as a cancel, or *)
(* the manager as a close or a crash ("lost").                            *)
(*                                                                         *)
(* Design: system-design.md kinds table and "Fold".                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANT MaxLen

HostKinds == {"start", "item", "compacted", "commit", "interrupt", "set", "child_choice", "mark"}
Kinds == HostKinds \cup {"created", "closed"}

VARIABLES
    log,     \* the session log as a sequence of kinds
    status,  \* "new", "open", "closed" or "down"
    fresh,   \* TRUE right after open(.resume), until the next turn starts
    why      \* for each line of the log: who ended it, for an "interrupt"

vars == <<log, status, fresh, why>>

Whys == {"-", "host", "cancel", "lost"}

Count(l, k) == Cardinality({i \in 1..Len(l) : l[i] = k})
Ends(l) == Count(l, "commit") + Count(l, "interrupt")
IsOpen(l) == Count(l, "start") > Ends(l)

Prefix(a, b) == Len(a) <= Len(b) /\ SubSeq(b, 1, Len(a)) = a

\* The open turn carries a mark: one after its start, since no line after
\* the start ended it.
Marked(l) ==
    /\ IsOpen(l)
    /\ \E i \in 1..Len(l) : l[i] = "mark" /\ \A j \in (i + 1)..Len(l) : l[j] # "start"

\* What the manager accepts from a host.
Valid(l, k) ==
    CASE k = "start"     -> ~IsOpen(l)
      [] k = "item"      -> IsOpen(l)
      [] k = "commit"    -> IsOpen(l)
      [] k = "interrupt" -> IsOpen(l)
      [] k = "compacted" -> TRUE
      [] k = "set"       -> TRUE
      [] k = "child_choice" -> TRUE
      [] k = "mark"      -> IsOpen(l) /\ ~Marked(l)

TypeOK ==
    /\ log \in Seq(Kinds)
    /\ status \in {"new", "open", "closed", "down"}
    /\ fresh \in BOOLEAN
    /\ why \in Seq(Whys) /\ Len(why) = Len(log)

Init ==
    /\ log = <<>>
    /\ status = "new"
    /\ fresh = FALSE
    /\ why = <<>>

\* The first turn publishes the session with line 1 (D2).
Create ==
    /\ status = "new"
    /\ log' = <<"created">>
    /\ why' = <<"-">>
    /\ status' = "open"
    /\ UNCHANGED fresh

\* A host asks to append k; only valid kinds are written.
Write(k) ==
    /\ status = "open"
    /\ Len(log) < MaxLen
    /\ Valid(log, k)
    /\ log' = Append(log, k)
    /\ why' = Append(why, IF k = "interrupt" THEN "host" ELSE "-")
    /\ fresh' = (fresh /\ k # "start")
    /\ UNCHANGED status

\* close(): an open turn is interrupted, then `closed` is appended. A marked
\* turn ends as cancelled.
Close ==
    /\ status = "open"
    /\ Len(log) + 2 <= MaxLen
    /\ log' = IF IsOpen(log)
                 THEN log \o <<"interrupt", "closed">>
                 ELSE Append(log, "closed")
    /\ why' = IF IsOpen(log)
                 THEN why \o <<IF Marked(log) THEN "cancel" ELSE "lost", "-">>
                 ELSE Append(why, "-")
    /\ status' = "closed"
    /\ fresh' = FALSE

\* fx dies with the session open.
Crash ==
    /\ status = "open"
    /\ status' = "down"
    /\ UNCHANGED <<log, fresh, why>>

\* open(.resume): a turn left open by a crash gets turn_interrupted, as a
\* cancel when it carries a mark.
Reopen ==
    /\ status \in {"closed", "down"}
    /\ Len(log) < MaxLen
    /\ log' = IF IsOpen(log) THEN Append(log, "interrupt") ELSE log
    /\ why' = IF Len(log') > Len(log) THEN Append(why, IF Marked(log) THEN "cancel" ELSE "lost") ELSE why
    /\ status' = "open"
    /\ fresh' = TRUE

Next ==
    \/ Create
    \/ \E k \in HostKinds : Write(k)
    \/ Close
    \/ Crash
    \/ Reopen

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

StartsWithCreated == Len(log) > 0 => log[1] = "created"

AtMostOneOpenTurn == Count(log, "start") - Ends(log) \in {0, 1}

ItemsInsideTurns ==
    \A i \in 1..Len(log) :
        log[i] = "item" => IsOpen(SubSeq(log, 1, i - 1))

EndsCloseATurn ==
    \A i \in 1..Len(log) :
        log[i] \in {"commit", "interrupt"} => IsOpen(SubSeq(log, 1, i - 1))

ClosedOnlyBetweenTurns ==
    \A i \in 1..Len(log) :
        log[i] = "closed" => ~IsOpen(SubSeq(log, 1, i - 1))

\* After open(.resume), no turn from the previous owner is still open.
NoStaleTurnAfterReopen == fresh => ~IsOpen(log)

\* A mark sits inside an open turn, once per turn.
MarkInsideTurns ==
    \A i \in 1..Len(log) :
        log[i] = "mark" => IsOpen(SubSeq(log, 1, i - 1)) /\ ~Marked(SubSeq(log, 1, i - 1))

\* The manager never ends a marked turn as a close or a crash, so no later
\* launch continues a turn the person cancelled (D108).
MarkedTurnEndsCancelled ==
    \A i \in 1..Len(log) :
        why[i] = "lost" => ~Marked(SubSeq(log, 1, i - 1))

(* Action property: the log is only ever extended, never rewritten. *)
AppendOnly == [][Prefix(log, log')]_vars
=============================================================================
