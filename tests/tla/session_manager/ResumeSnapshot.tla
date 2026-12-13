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
(* A snapshot may also name where a read of the subagent report lines     *)
(* starts: a line before which no report is owed. Reading from it gives   *)
(* the reports owed reading from line 1 does, whatever lines come after,  *)
(* an older fx's too (D115, `reports.zig` `lastQuietPoint`). A snapshot   *)
(* without it, an older fx's among them, reads from line 1, and so does   *)
(* one whose place names no line, or whose place an fx can't read         *)
(* (FXC-3593): later snapshots copy such a place, and the next place an   *)
(* open keeps replaces it.                                                *)
(*                                                                         *)
(* Design: system-design.md "Fold".                                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Vals, MaxLen, NoVal, Ids, Works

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

SnapIdx(l) == {i \in 1..Len(l) : l[i].k \in {"snap", "oldsnap", "badsnap"}}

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
    ELSE IF Head(l).k \in {"snap", "oldsnap", "badsnap"} THEN Strip(Tail(l))
         ELSE <<Head(l)>> \o Strip(Tail(l))

\* The works a child finished, and the reports the parent took, in the
\* lines from `from` on: what a read of the report lines from there folds.
FinishedFrom(l, from) == {l[i].v : i \in {j \in from..Len(l) : l[j].k = "finish"}}
TakenFrom(l, from) == {l[i].v : i \in {j \in from..Len(l) : l[j].k = "take"}}
OwedFrom(l, from) == FinishedFrom(l, from) \ TakenFrom(l, from)

\* No report is owed before line i: a read may start there.
Quiet(l, i) == OwedFrom(SubSeq(l, 1, i - 1), 1) = {}

\* The last such line, up to the next line written.
LastQuiet(l) ==
    LET q == {i \in 1..(Len(l) + 1) : Quiet(l, i)} IN
    CHOOSE i \in q : \A k \in q : k <= i

\* The place the newest snapshot keeps, or NoVal, and whether it names no
\* line (`badsnap`); where a read of the report lines starts (D115); and
\* when an open's fold keeps a later place: past where its read started.
Kept(l) == IF LastSnap(l) = 0 THEN NoVal ELSE l[LastSnap(l)].v
KeptKind(l) == IF LastSnap(l) # 0 /\ l[LastSnap(l)].k = "badsnap" THEN "badsnap" ELSE "snap"
ReadFrom(l) == IF Kept(l) = NoVal \/ KeptKind(l) = "badsnap" THEN 1 ELSE Kept(l)
KeepsPast(l) == LastQuiet(l) > ReadFrom(l)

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
    /\ log' = Append(log, Entry(KeptKind(log), Kept(log), Full(log)))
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
    /\ log' = Append(log, Entry(KeptKind(log), Kept(log), Opened(log)))
    /\ UNCHANGED down

\* A child finishes a work; the parent takes its report.
Finish(w) ==
    /\ Len(log) < MaxLen
    /\ w \notin FinishedFrom(log, 1)
    /\ log' = Append(log, Entry("finish", w, Empty))
    /\ UNCHANGED down

Take(w) ==
    /\ Len(log) < MaxLen
    /\ w \in OwedFrom(log, 1)
    /\ log' = Append(log, Entry("take", w, Empty))
    /\ UNCHANGED down

\* An open's report fold found a later place where nothing is owed, and
\* keeps it in a snapshot (D115).
KeepReportsFrom ==
    /\ Len(log) < MaxLen
    /\ KeepsPast(log)
    /\ log' = Append(log, Entry("snap", LastQuiet(log), Full(log)))
    /\ UNCHANGED down

\* A snapshot whose place names no line: an offset inside a line, or one
\* another program wrote with a valid checksum. A place whose shape fx
\* can't read decodes as none, as `Snapshot` writes with no place.
TamperMark(i) ==
    /\ Len(log) < MaxLen
    /\ log' = Append(log, Entry("badsnap", i, Full(log)))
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
\* `writeCacheSnapshot`).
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
    \/ \E w \in Works : Finish(w) \/ Take(w)
    \/ KeepReportsFrom
    \/ \E i \in 2..(Len(log) + 1) : TamperMark(i)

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

\* Reading the report lines from where the newest snapshot says gives the
\* reports owed reading from line 1, an older fx's lines included (D115).
ReportsFromMark == OwedFrom(log, ReadFrom(log)) = OwedFrom(log, 1)

\* A place that names no line does not outlast the next open that finds a
\* quiet place past line 1: that open's keep replaces it, so later opens
\* read from there again.
UnreadMarkReplaced == (KeptKind(log) = "badsnap" /\ LastQuiet(log) > 1) => KeepsPast(log)
=============================================================================
