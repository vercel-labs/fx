-------------------------- MODULE ResumeSnapshot --------------------------
(***************************************************************************)
(* Step: L2 fold and resume.                                              *)
(*                                                                         *)
(* open(.resume) folds from the newest snapshot instead of line 1. This  *)
(* spec states the contract that makes that safe: resuming from the      *)
(* newest snapshot gives exactly the state of a full replay, and the     *)
(* snapshot lines themselves can be dropped without changing any state.  *)
(* The Zig implementation must pass the same two checks as property      *)
(* tests.                                                                 *)
(*                                                                         *)
(* The state also keeps the open inputs: accepted, and neither delivered  *)
(* nor withdrawn, so a load reads only their lines. A snapshot an older   *)
(* fx wrote doesn't hold them, and a state resumed from it doesn't know   *)
(* them, so the reader scans the whole log, as it did before. Either way  *)
(* the reader's answer is the whole log's scan (`fold.zig` and            *)
(* `session_adapter.zig` `PendingInputsReader` property tests).           *)
(*                                                                         *)
(* Design: system-design.md "Fold".                                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Vals, MaxLen, NoVal, Ids

Empty == [pref |-> NoVal, turns |-> 0, open |-> FALSE, inputs |-> {}, known |-> TRUE]

\* Every line has the same record shape; `st` is used only by snapshots.
Entry(k, v, s) == [k |-> k, v |-> v, st |-> s]

Step(s, e) ==
    CASE e.k = "set"    -> [s EXCEPT !.pref = e.v]
      [] e.k = "start"  -> [s EXCEPT !.open = TRUE]
      [] e.k = "commit" -> [s EXCEPT !.open = FALSE, !.turns = @ + 1]
      [] e.k = "accept" -> IF s.known THEN [s EXCEPT !.inputs = @ \cup {e.v}] ELSE s
      [] e.k = "settle" -> IF s.known THEN [s EXCEPT !.inputs = @ \ {e.v}] ELSE s
      [] OTHER          -> s    \* snapshot lines change nothing

RECURSIVE FoldFrom(_, _, _)
FoldFrom(l, i, s) ==
    IF i > Len(l) THEN s ELSE FoldFrom(l, i + 1, Step(s, l[i]))

Full(l) == FoldFrom(l, 1, Empty)

SnapIdx(l) == {i \in 1..Len(l) : l[i].k \in {"snap", "oldsnap"}}

LastSnap(l) ==
    IF SnapIdx(l) = {} THEN 0
    ELSE CHOOSE i \in SnapIdx(l) : \A j \in SnapIdx(l) : j <= i

\* What open(.resume) computes: the newest snapshot, then fold the tail.
Resume(l) ==
    LET j == LastSnap(l) IN
    IF j = 0 THEN Full(l) ELSE FoldFrom(l, j + 1, l[j].st)

RECURSIVE Strip(_)
Strip(l) ==
    IF l = <<>> THEN <<>>
    ELSE IF Head(l).k \in {"snap", "oldsnap"} THEN Strip(Tail(l))
         ELSE <<Head(l)>> \o Strip(Tail(l))

VARIABLES log
vars == <<log>>

Init == log = <<>>

Set(v) ==
    /\ Len(log) < MaxLen
    /\ log' = Append(log, Entry("set", v, Empty))

Start ==
    /\ Len(log) < MaxLen
    /\ ~Full(log).open
    /\ log' = Append(log, Entry("start", NoVal, Empty))

Commit ==
    /\ Len(log) < MaxLen
    /\ Full(log).open
    /\ log' = Append(log, Entry("commit", NoVal, Empty))

\* Every id the log accepted, and every id it settled: what a scan of the
\* whole log reads.
Accepted(l) == {l[i].v : i \in {j \in 1..Len(l) : l[j].k = "accept"}}
Settled(l) == {l[i].v : i \in {j \in 1..Len(l) : l[j].k = "settle"}}
Scan(l) == Accepted(l) \ Settled(l)

\* Ids only grow, so each is accepted once; a settle names one accepted.
Accept(i) ==
    /\ Len(log) < MaxLen
    /\ i \notin Accepted(log)
    /\ \A j \in Accepted(log) : j < i
    /\ log' = Append(log, Entry("accept", i, Empty))

Settle(i) ==
    /\ Len(log) < MaxLen
    /\ i \in Accepted(log)
    /\ log' = Append(log, Entry("settle", i, Empty))

\* The manager writes a snapshot of the state folded so far. Snapshots
\* may land anywhere, including inside an open turn.
Snapshot ==
    /\ Len(log) < MaxLen
    /\ log' = Append(log, Entry("snap", NoVal, Full(log)))

\* An older fx's snapshot: everything but the open inputs.
OldSnapshot ==
    /\ Len(log) < MaxLen
    /\ log' = Append(log, Entry("oldsnap", NoVal, [Full(log) EXCEPT !.inputs = {}, !.known = FALSE]))

Next ==
    \/ \E v \in Vals : Set(v)
    \/ Start
    \/ Commit
    \/ \E i \in Ids : Accept(i) \/ Settle(i)
    \/ Snapshot
    \/ OldSnapshot

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

\* All but the open inputs, which a resume knows unless it starts at an
\* older fx's snapshot.
Rest(s) == [pref |-> s.pref, turns |-> s.turns, open |-> s.open]

ResumeEqualsFullReplay ==
    /\ Rest(Resume(log)) = Rest(Full(log))
    /\ Resume(log).known => Resume(log) = Full(log)

\* What the pending-input reader answers: the resumed state's open inputs,
\* or a scan of the whole log when it doesn't know them.
Pending(l) == IF Resume(l).known THEN Resume(l).inputs ELSE Scan(l)

PendingInputsAreTheScan == Pending(log) = Scan(log)

\* A state folded from line 1 always knows them.
FullReplayKnowsInputs == Full(log).known

SnapshotsAreIgnorable == Full(Strip(log)) = Full(log)
=============================================================================
