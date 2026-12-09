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
(* An open for writing counts what an older fx's newest snapshot lacks    *)
(* from the lines before it, then writes the state it opened as a         *)
(* snapshot, once, so the next open counts nothing (D114, `session.zig`   *)
(* `openResume`, its property tests).                                     *)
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

\* `down`: the log takes no more lines, as after a failed write that
\* fails the session.
VARIABLES log, down
vars == <<log, down>>

Init == log = <<>> /\ down = FALSE

Set(v) ==
    /\ Len(log) < MaxLen
    /\ log' = Append(log, Entry("set", v, Empty))
    /\ UNCHANGED down

Start ==
    /\ Len(log) < MaxLen
    /\ ~Full(log).open
    /\ log' = Append(log, Entry("start", NoVal, Empty))
    /\ UNCHANGED down

Commit ==
    /\ Len(log) < MaxLen
    /\ Full(log).open
    /\ log' = Append(log, Entry("commit", NoVal, Empty))
    /\ UNCHANGED down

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
    /\ UNCHANGED down

Settle(i) ==
    /\ Len(log) < MaxLen
    /\ i \in Accepted(log)
    /\ log' = Append(log, Entry("settle", i, Empty))
    /\ UNCHANGED down

\* The manager writes a snapshot of the state folded so far. Snapshots
\* may land anywhere, including inside an open turn.
Snapshot ==
    /\ Len(log) < MaxLen
    /\ log' = Append(log, Entry("snap", NoVal, Full(log)))
    /\ UNCHANGED down

\* The newest snapshot lacks the open inputs, which an open counts again.
Lacks(l) == LastSnap(l) # 0 /\ ~l[LastSnap(l)].st.known

\* What open(.resume) for writing computes: the newest snapshot, with the
\* inputs it lacks counted from the lines up to it, then the tail.
Opened(l) ==
    LET j == LastSnap(l)
        st == IF j = 0 THEN Empty
              ELSE IF l[j].st.known THEN l[j].st
              ELSE [l[j].st EXCEPT !.inputs = Scan(SubSeq(l, 1, j)), !.known = TRUE]
    IN IF j = 0 THEN Full(l) ELSE FoldFrom(l, j + 1, st)

\* An open for writing whose newest snapshot lacks what it counted writes
\* the state it opened as a snapshot (D114).
Open ==
    /\ Len(log) < MaxLen
    /\ Lacks(log)
    /\ log' = Append(log, Entry("snap", NoVal, Opened(log)))
    /\ UNCHANGED down

\* The open's snapshot write fails: a full disk, a quota, an I/O error.
\* The log is cut back to where the write began and stays up, so the open
\* goes on with what it counted and the next open writes it (D114).
OpenWriteFails ==
    /\ Lacks(log)
    /\ log' = log
    /\ down' = FALSE

\* The snapshot after an append's or an import's batch fails to write. As
\* the open's, it is cut back and the log stays up, so the batch already
\* written stands and a later snapshot writes it (`session.zig`
\* `writeSnapshot`).
SnapshotWriteFails ==
    /\ UNCHANGED log
    /\ down' = FALSE

\* An older fx's snapshot: everything but the open inputs.
OldSnapshot ==
    /\ Len(log) < MaxLen
    /\ log' = Append(log, Entry("oldsnap", NoVal, [Full(log) EXCEPT !.inputs = {}, !.known = FALSE]))
    /\ UNCHANGED down

Next ==
    \/ \E v \in Vals : Set(v)
    \/ Start
    \/ Commit
    \/ \E i \in Ids : Accept(i) \/ Settle(i)
    \/ Snapshot
    \/ SnapshotWriteFails
    \/ OldSnapshot
    \/ Open
    \/ OpenWriteFails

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

\* An open for writing gets the state of a full replay, open inputs too.
OpenEqualsFullReplay == Opened(log) = Full(log)

\* The snapshot an open writes leaves nothing for the next open to count.
UpgradesOnce == [][Open => ~Lacks(log')]_vars

\* A failed snapshot write neither fails the open nor leaves a torn line
\* that a later line lands after.
FailedWriteKeepsOpen == ~down
NoTornLineBeforeAnother == \A i \in 1..(Len(log) - 1) : log[i].k # "torn"
=============================================================================
