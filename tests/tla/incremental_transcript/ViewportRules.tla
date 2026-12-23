------------------------ MODULE ViewportRules ------------------------
\* A small model of the shell-command projection rules:
\* - only rows of the last open group (the open group here) that holds a
\*   queued call read the viewport (`live_rows`);
\* - the memo keeps the first queued index and the viewport; when that
\*   differs from now, the floor lowers to the group start of the lower of
\*   the old and new first queued indices;
\* - the memo covers the longest common id prefix, with the kept count guard
\*   when the entry list got shorter;
\* - a commit whose ids lose their prefix notes the visible turn start,
\*   where hidden marks do not count as boundaries.
\*
\* The start has a finished group before the open one, and a queued row
\* next to a done row. FinishedRowReused checks the finished row is not
\* rebuilt when only the open group's viewport answer changes.

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Mutant, MaxItems, Vals, Viewports, MaxSteps

Clean == MaxItems + 1
OpenGroup == 2
FinishedRowIndex == 2

VARIABLES entries, viewport, memo, floor, prepared, screen, nextId, steps,
          last_start, last_memo_clean

vars == <<entries, viewport, memo, floor, prepared, screen, nextId, steps,
          last_start, last_memo_clean>>

Min2(a, b) == IF a < b THEN a ELSE b
MinSet(S) == CHOOSE x \in S : \A y \in S : x <= y
MaxSet(S) == CHOOSE x \in S : \A y \in S : x >= y

Visible(n, i) == ~n[i].hidden
IsToolKind(k) == k \in {"tool", "queued"}
IsBoundaryKind(k) == k \in {"user", "summary"}

Ids(n) == [i \in 1..Len(n) |-> n[i].id]

FirstQueued(n) ==
    LET q == {i \in 1..Len(n) : Visible(n, i) /\ n[i].kind = "queued"}
    IN IF q = {} THEN 0 ELSE MinSet(q)

QueuedState(n, v) ==
    LET f == FirstQueued(n)
    IN IF v = 0 \/ f = 0 THEN <<0, 0>> ELSE <<f, v>>

LowerFirst(a, b) ==
    IF a = 0 THEN b ELSE IF b = 0 THEN a ELSE Min2(a, b)

GroupStart(n, idx) ==
    LET j == Min2(idx, Len(n))
    IN IF j = 0 THEN 0
       ELSE LET g == n[j].grp
                members == IF g = 0 THEN {j}
                           ELSE {i \in 1..Len(n) : n[i].grp = g}
            IN MinSet(members)

QueuedFloor(n, oldq, newq) ==
    IF Mutant = "ignores-queued" THEN Clean
    ELSE IF oldq = newq THEN Clean
    ELSE LET idx == IF Mutant = "only-new-queued"
                    THEN newq[1]
                    ELSE LowerFirst(oldq[1], newq[1])
         IN IF idx = 0 THEN Clean ELSE GroupStart(n, idx)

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

HasQueuedOpen(n) ==
    \E i \in 1..Len(n) :
        Visible(n, i) /\ n[i].kind = "queued" /\ n[i].grp = OpenGroup

RowView(n, i, v) ==
    IF n[i].grp = OpenGroup /\ HasQueuedOpen(n) /\ v > 0 THEN v ELSE 0

Out(n, i, v) ==
    IF ~Visible(n, i)
    THEN <<"hidden", n[i].id>>
    ELSE <<"row", n[i].kind, n[i].id, n[i].val, PeerVals(n, i), RowView(n, i, v)>>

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

RemoveAt(s, i) ==
    [j \in 1..(Len(s) - 1) |-> IF j < i THEN s[j] ELSE s[j + 1]]

ReplaceAt(n, i, id, val) ==
    [n EXCEPT ![i] = [@ EXCEPT !.id = id, !.val = val]]

SetKind(n, i, k) ==
    [n EXCEPT ![i] = [@ EXCEPT !.kind = k]]

Init ==
    /\ entries =
        << [id |-> 1, kind |-> "user", val |-> 1, hidden |-> FALSE, grp |-> 0],
           [id |-> 2, kind |-> "tool", val |-> 1, hidden |-> FALSE, grp |-> 1],
           [id |-> 3, kind |-> "summary", val |-> 1, hidden |-> TRUE, grp |-> 0],
           [id |-> 4, kind |-> "tool", val |-> 1, hidden |-> FALSE, grp |-> OpenGroup],
           [id |-> 5, kind |-> "queued", val |-> 1, hidden |-> FALSE, grp |-> OpenGroup] >>
    /\ viewport = 1
    /\ memo = [valid |-> FALSE, ids |-> <<>>, outs |-> <<>>, queued |-> <<0, 0>>]
    /\ floor = Clean
    /\ prepared = FALSE
    /\ screen = <<>>
    /\ nextId = 6
    /\ steps = 0
    /\ last_start = 0
    /\ last_memo_clean = FALSE

Prepare ==
    /\ steps < MaxSteps
    /\ ~prepared
    /\ LET n == entries
           m == memo
           v == viewport
           count == Len(n)
           covered == IF m.valid THEN LongestPrefix(m.ids, Ids(n)) ELSE 0
           kept == Len(m.ids)
           qnew == QueuedState(n, v)
           qfloor == QueuedFloor(n, m.queued, qnew)
           eff == Min2(floor, qfloor)
           reuse == m.valid /\ eff = Clean /\ covered = count /\ kept <= count
           raw == IF reuse THEN count + 1
                  ELSE IF ~m.valid THEN 1
                  ELSE IF eff = Clean THEN Min2(covered + 1, count + 1)
                  ELSE Min2(Min2(eff, covered + 1), count + 1)
           f == IF raw > count THEN raw ELSE GroupStart(n, raw)
           new == IF count = 0 THEN <<>>
                  ELSE [i \in 1..count |-> IF i < f THEN m.outs[i] ELSE Out(n, i, v)]
       IN /\ screen' = new
          /\ memo' = [valid |-> TRUE, ids |-> Ids(n), outs |-> new, queued |-> qnew]
          /\ floor' = Clean
          /\ prepared' = TRUE
          /\ last_start' = f
          /\ last_memo_clean' = (m.valid /\ floor = Clean)
    /\ steps' = steps + 1
    /\ UNCHANGED <<entries, viewport, nextId>>

Viewport(v) ==
    /\ steps < MaxSteps
    /\ v \in Viewports
    /\ viewport # v
    /\ viewport' = v
    /\ prepared' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<entries, memo, floor, screen, nextId, last_start, last_memo_clean>>

BudgetGone ==
    /\ steps < MaxSteps
    /\ viewport # 0
    /\ viewport' = 0
    /\ prepared' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<entries, memo, floor, screen, nextId, last_start, last_memo_clean>>

CommitNote(old, new) ==
    LET p == FirstDiffPos(old, new)
        x == IF p <= 1 THEN 1 ELSE Min2(p - 1, Len(new))
        note == IF Mutant = "note-first-diff" THEN Min2(p, Len(new) + 1)
                ELSE IF Mutant = "hidden-marks-count" THEN TurnStartMode(new, x, TRUE)
                ELSE TurnStartMode(new, x, FALSE)
    IN Min2(floor, note)

QueuedToRunning ==
    /\ steps < MaxSteps
    /\ \E idx \in 1..Len(entries) :
         entries[idx].kind = "queued" /\
         /\ entries' = SetKind(entries, idx, "tool")
         /\ floor' = Min2(floor, idx)
    /\ prepared' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<viewport, memo, screen, nextId, last_start, last_memo_clean>>

NewQueued ==
    /\ steps < MaxSteps
    /\ Len(entries) < MaxItems
    /\ entries' = Append(entries, [id |-> nextId, kind |-> "queued", val |-> 1,
                                    hidden |-> FALSE, grp |-> OpenGroup])
    /\ nextId' = nextId + 1
    /\ prepared' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<viewport, memo, floor, screen, last_start, last_memo_clean>>

ReplaceQueued ==
    /\ steps < MaxSteps
    /\ \E idx \in 1..Len(entries) :
         entries[idx].kind = "queued" /\
         \E val \in Vals :
              LET new == ReplaceAt(entries, idx, nextId, val)
              IN /\ entries' = new
                 /\ floor' = CommitNote(entries, new)
    /\ nextId' = nextId + 1
    /\ prepared' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<viewport, memo, screen, last_start, last_memo_clean>>

DropQueued ==
    /\ steps < MaxSteps
    /\ \E idx \in 1..Len(entries) :
         entries[idx].kind = "queued" /\
         LET new == RemoveAt(entries, idx)
         IN /\ entries' = new
            /\ floor' = CommitNote(entries, new)
    /\ prepared' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<viewport, memo, screen, nextId, last_start, last_memo_clean>>

Next == Prepare
    \/ \E vp \in Viewports : Viewport(vp)
    \/ BudgetGone
    \/ QueuedToRunning
    \/ NewQueued
    \/ ReplaceQueued
    \/ DropQueued
    \/ (steps >= MaxSteps /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ Len(entries) <= MaxItems
    /\ steps <= MaxSteps
    /\ (viewport = 0 \/ viewport \in Viewports)
    /\ last_start <= Len(entries) + 1

ShownMatchesFull ==
    prepared => screen = Full(entries, viewport)

FinishedRowReused ==
    prepared => (~last_memo_clean \/ last_start > FinishedRowIndex)
=============================================================================
