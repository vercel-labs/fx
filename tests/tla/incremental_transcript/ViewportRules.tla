------------------------ MODULE ViewportRules ------------------------
\* A small model of the shell-command projection rules:
\* - the viewport (`live_rows`) is in the memo key only while a pending
\*   request exists;
\* - the memo covers the longest common id prefix, with the kept count guard
\*   when the entry list got shorter;
\* - a commit whose ids lose their prefix notes the visible turn start,
\*   where hidden marks do not count as boundaries.
\*
\* This model focuses on those decisions; the larger IncrementalTranscript
\* model's step-floor abstraction does not carry entry ids, hidden marks, or
\* a viewport key.

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Mutant, MaxItems, Vals, Viewports, MaxSteps

Clean == MaxItems + 1

VARIABLES entries, viewport, memo, floor, prepared, screen, nextId, steps

vars == <<entries, viewport, memo, floor, prepared, screen, nextId, steps>>

Min2(a, b) == IF a < b THEN a ELSE b
MinSet(S) == CHOOSE x \in S : \A y \in S : x <= y
MaxSet(S) == CHOOSE x \in S : \A y \in S : x >= y

Visible(n, i) == ~n[i].hidden
IsToolKind(k) == k \in {"tool", "pending"}
IsBoundaryKind(k) == k \in {"user", "summary"}

Ids(n) == [i \in 1..Len(n) |-> n[i].id]

HasPending(n) == \E i \in 1..Len(n) : n[i].kind = "pending"

\* The visible turn holds rows across hidden marks; a hidden mark is not a
\* boundary because compact grouping skips hidden entries.
LastVisibleBoundary(n, idx) ==
    LET b == {i \in 1..idx : Visible(n, i) /\ IsBoundaryKind(n[i].kind)}
    IN IF b = {} THEN 0 ELSE MaxSet(b)

PeerVals(n, i) ==
    LET peers == {k \in 1..Len(n) :
        IsToolKind(n[k].kind) /\ Visible(n, k) /\
        LastVisibleBoundary(n, k) = LastVisibleBoundary(n, i)}
    IN {n[k].val : k \in peers}

ViewValue(n, v) == IF HasPending(n) THEN v ELSE 0

Out(n, i, v) ==
    IF ~Visible(n, i)
    THEN <<"hidden", n[i].id>>
    ELSE <<"row", n[i].kind, n[i].id, n[i].val, PeerVals(n, i), ViewValue(n, v)>>

Full(n, v) == IF Len(n) = 0 THEN <<>> ELSE [i \in 1..Len(n) |-> Out(n, i, v)]

\* Turn start, 1-based. `countHidden` models the mutant that counts hidden marks.
TurnStartMode(n, idx, countHidden) ==
    IF Len(n) = 0 THEN 1
    ELSE LET x == Min2(idx, Len(n))
             vis(i) == IF countHidden THEN TRUE ELSE Visible(n, i)
             starts_user == n[x].kind = "user" /\ vis(x)
             before == {i \in 1..(x - 1) : vis(i) /\ IsBoundaryKind(n[i].kind)}
             nearest == IF before = {} THEN 0 ELSE MaxSet(before)
             base == IF starts_user THEN x
                     ELSE IF nearest = 0 THEN 1
                     ELSE IF n[nearest].kind = "user" THEN nearest
                     ELSE nearest + 1
             suffix == {i \in base..Len(n) : vis(i) /\ n[i].kind = "summary"}
             ends_before == {i \in 1..(x - 1) : vis(i) /\ n[i].kind = "summary"}
         IN IF suffix = {} THEN base
            ELSE IF ends_before = {} THEN 1
            ELSE MaxSet(ends_before) + 1

\* The first position whose id differs, or min length + 1 when one is a prefix.
FirstDiffPos(a, b) ==
    LET m == Min2(Len(a), Len(b))
        bad == {i \in 1..m : a[i].id # b[i].id}
    IN IF bad = {} THEN m + 1 ELSE MinSet(bad)

LongestPrefix(a, b) ==
    IF Len(a) = 0 \/ Len(b) = 0 THEN 0
    ELSE LET m == Min2(Len(a), Len(b))
             bad == {i \in 1..m : a[i] # b[i]}
         IN IF bad = {} THEN m ELSE MinSet(bad) - 1

KeyView(n, v) == IF Mutant = "key-without-viewport" THEN 0 ELSE ViewValue(n, v)
MemoViewMatches(m, n, v) == m.view = KeyView(n, v)

Init ==
    /\ entries =
        << [id |-> 1, kind |-> "user", val |-> 1, hidden |-> FALSE],
           [id |-> 2, kind |-> "tool", val |-> 1, hidden |-> FALSE],
           [id |-> 3, kind |-> "summary", val |-> 1, hidden |-> TRUE],
           [id |-> 4, kind |-> "tool", val |-> 1, hidden |-> FALSE],
           [id |-> 5, kind |-> "pending", val |-> 1, hidden |-> FALSE] >>
    /\ viewport = 1
    /\ memo = [valid |-> FALSE, ids |-> <<>>, outs |-> <<>>, view |-> 0]
    /\ floor = Clean
    /\ prepared = FALSE
    /\ screen = <<>>
    /\ nextId = 6
    /\ steps = 0

Prepare ==
    /\ steps < MaxSteps
    /\ ~prepared
    /\ LET n == entries
           m == memo
           v == viewport
           key_ok == m.valid /\ MemoViewMatches(m, n, v)
           covered == IF key_ok THEN LongestPrefix(m.ids, Ids(n)) ELSE 0
           count == Len(n)
           kept == Len(m.ids)
           reuse == key_ok /\ floor = Clean /\ covered = count /\ kept <= count
           f == IF reuse THEN count + 1
                ELSE IF ~key_ok THEN 1
                ELSE IF floor = Clean THEN Min2(covered + 1, count + 1)
                ELSE Min2(Min2(floor, covered + 1), count + 1)
           new == IF count = 0 THEN <<>>
                  ELSE [i \in 1..count |-> IF i < f THEN m.outs[i] ELSE Out(n, i, v)]
       IN /\ screen' = new
          /\ memo' = [valid |-> TRUE, ids |-> Ids(n), outs |-> new, view |-> KeyView(n, v)]
          /\ floor' = Clean
          /\ prepared' = TRUE
    /\ steps' = steps + 1
    /\ UNCHANGED <<entries, viewport, nextId>>

Viewport(v) ==
    /\ steps < MaxSteps
    /\ v \in Viewports
    /\ viewport # v
    /\ viewport' = v
    /\ prepared' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<entries, memo, floor, screen, nextId>>

CommitNote(old, new) ==
    LET p == FirstDiffPos(old, new)
        x == IF p <= 1 THEN 1 ELSE Min2(p - 1, Len(new))
        note == IF Mutant = "note-first-diff" THEN Min2(p, Len(new) + 1)
                ELSE IF Mutant = "hidden-marks-count" THEN TurnStartMode(new, x, TRUE)
                ELSE TurnStartMode(new, x, FALSE)
    IN Min2(floor, note)

ReplacePending(v) ==
    /\ steps < MaxSteps
    /\ Len(entries) = 5
    /\ entries[5].kind = "pending"
    /\ v \in Vals
    /\ LET new == [entries EXCEPT ![5] = [@ EXCEPT !.id = nextId, !.val = v]]
       IN /\ entries' = new
          /\ floor' = CommitNote(entries, new)
          /\ nextId' = nextId + 1
    /\ prepared' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<viewport, memo, screen>>

DropLast ==
    /\ steps < MaxSteps
    /\ Len(entries) = 5
    /\ entries[5].kind = "pending"
    /\ LET new == SubSeq(entries, 1, 4)
       IN /\ entries' = new
          /\ floor' = CommitNote(entries, new)
    /\ prepared' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<viewport, memo, screen, nextId>>

Next == Prepare
    \/ \E vp \in Viewports : Viewport(vp)
    \/ \E val \in Vals : ReplacePending(val)
    \/ DropLast
    \/ (steps >= MaxSteps /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ Len(entries) <= MaxItems
    /\ steps <= MaxSteps

ShownMatchesFull ==
    prepared => screen = Full(entries, viewport)
=============================================================================
