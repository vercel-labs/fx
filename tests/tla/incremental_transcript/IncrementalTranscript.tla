------------------------ MODULE IncrementalTranscript ------------------------
\* How the TUI transcript turns its content into the rows it shows, and what
\* each event costs. The content is a notebook per transcript (the main one
\* and a subagent's, `TranscriptRuntime.swapSlot`): entries, each with the
\* tool detail its row reads, in steps; only the last step is live. A row's
\* output reads its own entry and detail, every member of its step (a tool
\* group's header counts them), the width, and whether the turn ended (the
\* turn's end marks unfinished rows cancelled).
\*
\* In the code (`src/ui/transcript/`):
\*   notes[s]        `TranscriptNotebook.entries` and `.tool_details`
\*   Prepare         `source_preparation.prepareTranscriptSourceInternal`:
\*                   the tool-group projection, the command output overrides,
\*                   and the render
\*   memo, floor     design A's derived caches and dirty floor, which live in
\*                   the notebook beside the content (`derived/derived.zig`:
\*                   the tool-group projection with the command output
\*                   overrides, and its floor). A row's override reads only
\*                   its own entry and detail, so the code keeps the memo's
\*                   overrides below the floor even when it projects the
\*                   step again from its first row; `Out` folds both in
\*   Begin..Commit   one store mutation (`store.zig`): today a shadow copy of
\*                   the notebook (`cloneMutationState`) that is swapped in,
\*                   but a command output write applies in place and puts
\*                   back what it changed when an allocation fails
\*                   (`command_output_runtime.zig`), as design a's does
\*   work            what the last event cost: rows rebuilt (projected,
\*                   formatted, rendered), rows scanned (hashed or compared),
\*                   and rows copied
\*
\* Design:
\*   "current"  every preparation rebuilds every row, the frozen prefix key
\*              hashes every row, and every mutation copies the notebook.
\*   "a"        the store's one write path lowers the notebook's dirty floor
\*              to the first row it changed; a preparation reuses the memo
\*              below the floor's step and rebuilds from there. Mutations
\*              reserve, then apply in place.
\*   "ashadow"  design a's floor and memo with today's shadow copies and
\*              today's frozen prefix key, which still hashes every row: the
\*              code now, but for command output writes, which apply in
\*              place as design a's do. A shadow notes into its own floor and
\*              reads its source's memo without writing it; its commit hands
\*              over its notes. A write that changes nothing notes nothing.
\*   "b"        each preparation keys every row by its content and reuses a
\*              row whose key did not change. Mutations reserve, then apply
\*              in place.
\*   "bshadow"  design b that keeps today's shadow copies.
\*
\* A resize, a turn's end, a change to a row of an older step, and a dropped
\* front are rare. Each may cost one rebuild of the history once (`exempt`):
\* a resize must reprint the whole history (a ruling, `ResizeReprints`).

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Design, Mutant, Class, MaxItems, MaxOther, Vals, StepCap, MaxSteps

Slots == {1, 2}
ColsSet == {1, 2}
Clean == MaxItems + 1
\* The subagent's notebook stays small: one row shows a memo on the wrong one.
Cap(s) == IF s = 1 THEN MaxItems ELSE MaxOther
NoMutation == [kind |-> "none"]
NoWork == [rebuild |-> 0, scan |-> 0, copy |-> 0, bound |-> 0]
NoTouch == MaxSteps + 1

VARIABLES notes, ended, steps, onScreen, cols, screen, memo, floor,
          pending, work, exempt, prepared, reprint, touched

vars == <<notes, ended, steps, onScreen, cols, screen, memo, floor,
          pending, work, exempt, prepared, reprint, touched>>

\* `touched[s]`: the first step a write reached since slot s last prepared.
\* `exempt`: a rare event came since the last preparation, so the next one
\* may rebuild the history once. `reprint`: "due" after a resize until a
\* preparation reprints; then "all" or "part" until the next event.

-----------------------------------------------------------------------------
\* What the person must see: the full render of the notebook on screen.

Min(a, b) == IF a < b THEN a ELSE b
GroupVals(n, st) == {n[j].val : j \in {k \in DOMAIN n : n[k].step = st}}
Out(n, i, c, e) == <<n[i].val, n[i].det, c, e, GroupVals(n, n[i].step)>>
Full(n, c, e) == [i \in 1..Len(n) |-> Out(n, i, c, e)]
GroupStart(n, i) == CHOOSE j \in 1..i :
    /\ n[j].step = n[i].step
    /\ \A k \in 1..i : n[k].step = n[i].step => j <= k
LiveCount(s) == Cardinality({i \in DOMAIN notes[s] : notes[s][i].step = steps[s]})

\* Design b's key: every input the row reads. Mutant "key-skips-ended" leaves
\* out the turn's end, as a key that misses a field the render reads.
Key(n, i, c, e) ==
    IF Mutant = "key-skips-ended" THEN <<n[i], c, GroupVals(n, n[i].step)>>
    ELSE <<n[i], c, e, GroupVals(n, n[i].step)>>

\* The memo a preparation of slot s reads. Mutant "memo-on-screen" keeps one
\* memo for the screen, not one per notebook, so it survives a slot swap.
MemoSlot(s) == IF Mutant = "memo-on-screen" THEN 1 ELSE s

EmptyMemo == [outs |-> <<>>, keys |-> <<>>, cols |-> 0, valid |-> FALSE]

Init ==
    /\ notes = [s \in Slots |-> <<>>]
    /\ ended = [s \in Slots |-> FALSE]
    /\ steps = [s \in Slots |-> 1]
    /\ onScreen = 1
    /\ cols = 1
    /\ screen = <<>>
    /\ memo = [s \in Slots |-> EmptyMemo]
    /\ floor = [s \in Slots |-> Clean]
    /\ pending = NoMutation
    /\ work = NoWork
    /\ exempt = FALSE
    /\ prepared = FALSE
    /\ reprint = "none"
    /\ touched = [s \in Slots |-> NoTouch]

\* Every event but a preparation: a rare one starts an exemption; any event
\* after a preparation ends the last one.
ExemptAfter(rare) == rare \/ (exempt /\ ~prepared)
ReprintAfter == IF reprint = "due" THEN "due" ELSE "none"

-----------------------------------------------------------------------------
\* Store mutations. Each writes an entry's value and its tool detail; a
\* failed allocation in between must leave both as they were (`Atomic`).

InPlace == Design \in {"a", "b"}
Floored == Design \in {"a", "ashadow"}

CanEdit(s, i, live) ==
    /\ i \in DOMAIN notes[s]
    /\ IF live THEN notes[s][i].step = steps[s] ELSE notes[s][i].step < steps[s]

\* One begin for every kind: "append" adds a row to the live step, "live"
\* edits a row of it, "old" edits a row of an older step.
Begin(s, kind, i, v) ==
    /\ pending = NoMutation
    /\ ~ended[s]
    /\ CASE kind = "append" -> Len(notes[s]) < Cap(s) /\ LiveCount(s) < StepCap /\ i = Len(notes[s]) + 1
         [] kind = "live" -> CanEdit(s, i, TRUE)
         [] kind = "old" -> CanEdit(s, i, FALSE)
    /\ pending' = [kind |-> kind, slot |-> s, index |-> i, val |-> v,
                   phase |-> IF InPlace THEN "reserve" ELSE "shadow"]
    \* Today's shadow copies the whole notebook before it changes anything.
    /\ work' = [NoWork EXCEPT !.copy = IF InPlace THEN 0 ELSE Len(notes[s])]
    /\ exempt' = ExemptAfter(kind = "old")
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, screen, memo, floor, touched>>

\* A write of the value an entry and its detail hold already.
SameValue(m) ==
    /\ m.index \in DOMAIN notes[m.slot]
    /\ notes[m.slot][m.index].val = m.val
    /\ notes[m.slot][m.index].det = m.val

Written(s, i, v, valOnly) ==
    IF i = Len(notes[s]) + 1
    THEN Append(notes[s], [val |-> v, det |-> IF valOnly THEN 0 ELSE v, step |-> steps[s]])
    ELSE [notes[s] EXCEPT ![i] = [@ EXCEPT !.val = v, !.det = IF valOnly THEN @ ELSE v]]

\* The floor the store's write path leaves. Mutant "missed-bump" is a write
\* to an older step's row that does not go through it, and mutant
\* "noop-moves-floor" a write that notes a row it leaves as it was.
FloorAfter(m) ==
    IF ~Floored THEN floor
    ELSE IF Mutant = "missed-bump" /\ m.kind = "old" THEN floor
    ELSE IF SameValue(m) /\ Mutant # "noop-moves-floor" THEN floor
    ELSE [floor EXCEPT ![m.slot] = Min(@, m.index)]

\* What changed: a write that leaves its row as it was changes nothing.
TouchedAfter(m) ==
    LET st == IF m.index \in DOMAIN notes[m.slot] THEN notes[m.slot][m.index].step
              ELSE steps[m.slot]
    IN IF SameValue(m) THEN touched ELSE [touched EXCEPT ![m.slot] = Min(@, st)]

\* The step that cannot fail: a shadow's swap, or an in-place apply whose
\* memory was reserved.
Commit ==
    /\ pending # NoMutation
    /\ pending.phase \in {"shadow", "apply"}
    /\ notes' = [notes EXCEPT ![pending.slot] = Written(pending.slot, pending.index, pending.val, FALSE)]
    /\ floor' = FloorAfter(pending)
    /\ touched' = TouchedAfter(pending)
    /\ pending' = NoMutation
    /\ prepared' = FALSE
    /\ UNCHANGED <<ended, steps, onScreen, cols, screen, memo, work, exempt,
                   reprint>>

\* Reserve every allocation the mutation needs. Mutant "apply-before-reserve"
\* writes the entry first, as an in-place edit that has not reserved does.
Reserve ==
    /\ pending # NoMutation
    /\ pending.phase = "reserve"
    /\ IF Mutant = "apply-before-reserve"
       THEN /\ notes' = [notes EXCEPT ![pending.slot] = Written(pending.slot, pending.index, pending.val, TRUE)]
            /\ floor' = FloorAfter(pending)
            /\ touched' = TouchedAfter(pending)
       ELSE UNCHANGED <<notes, floor, touched>>
    /\ pending' = [pending EXCEPT !.phase = "apply"]
    /\ UNCHANGED <<ended, steps, onScreen, cols, screen, memo, work, exempt,
                   prepared, reprint>>

\* Design ashadow's shadow prepares what it will commit. It reads the
\* source's memo and keeps its own copy, so this step changes nothing the
\* model holds; mutant "shadow-writes-memo" keeps the shadow's rows as the
\* source's memo and settles its floor, as a shadow that writes the memo it
\* borrowed does. A failed shadow then leaves a memo of rows never committed.
ShadowPrepare ==
    /\ Design = "ashadow"
    /\ Mutant = "shadow-writes-memo"
    /\ pending # NoMutation
    /\ pending.phase = "shadow"
    /\ LET s == pending.slot
           n == Written(s, pending.index, pending.val, FALSE)
       IN /\ memo' = [memo EXCEPT ![s] = [outs |-> Full(n, cols, ended[s]), keys |-> <<>>, cols |-> cols, valid |-> TRUE]]
          /\ floor' = [floor EXCEPT ![s] = Clean]
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, screen, pending, work,
                   exempt, prepared, reprint, touched>>

\* An allocation fails: the shadow's work, or the reservation.
Fail ==
    /\ Class = "nonideal"
    /\ pending # NoMutation
    /\ \/ pending.phase = "shadow"
       \/ pending.phase = "reserve" /\ Mutant # "apply-before-reserve"
       \/ pending.phase = "apply" /\ Mutant = "apply-before-reserve"
    /\ pending' = NoMutation
    /\ prepared' = FALSE
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, screen, memo, floor,
                   work, exempt, reprint, touched>>

-----------------------------------------------------------------------------
\* Other events.

NewStep(s) ==
    /\ pending = NoMutation
    /\ ~ended[s]
    /\ steps[s] < MaxSteps
    /\ LiveCount(s) > 0
    /\ steps' = [steps EXCEPT ![s] = @ + 1]
    /\ exempt' = ExemptAfter(FALSE)
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ work' = NoWork
    /\ UNCHANGED <<notes, ended, onScreen, cols, screen, memo, floor, pending, touched>>

\* The turn summary arrives: every row of the turn may change, so the store
\* dirties the turn from its start. Mutant "floor-skips-reach" dirties only
\* the summary's own row.
TurnEnd(s) ==
    /\ pending = NoMutation
    /\ ~ended[s]
    /\ ended' = [ended EXCEPT ![s] = TRUE]
    /\ floor' = IF Floored /\ Mutant # "floor-skips-reach"
                THEN [floor EXCEPT ![s] = 1] ELSE floor
    /\ exempt' = TRUE
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ work' = NoWork
    /\ UNCHANGED <<notes, steps, onScreen, cols, screen, memo, pending, touched>>

\* A streamed word: only the assistant tail changes, never the notebook.
StreamWord ==
    /\ pending = NoMutation
    /\ exempt' = ExemptAfter(FALSE)
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ work' = NoWork
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, screen, memo, floor,
                   pending, touched>>

Resize ==
    /\ pending = NoMutation
    /\ cols' \in ColsSet \ {cols}
    /\ reprint' = "due"
    /\ exempt' = TRUE
    /\ prepared' = FALSE
    /\ work' = NoWork
    /\ UNCHANGED <<notes, ended, steps, onScreen, screen, memo, floor, pending, touched>>

\* The person opens the other agent's screen.
Swap ==
    /\ pending = NoMutation
    /\ onScreen' = 3 - onScreen
    /\ exempt' = TRUE
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ work' = NoWork
    /\ UNCHANGED <<notes, ended, steps, cols, screen, memo, floor, pending, touched>>

-----------------------------------------------------------------------------
\* One preparation of the notebook on screen. `Bound` is what changed: the
\* rows from the first step a write reached since the last preparation.

Bound(s, n) == Cardinality({i \in DOMAIN n : n[i].step >= touched[s]})

PrepareCurrent(n, c, e) ==
    /\ screen' = Full(n, c, e)
    /\ work' = [rebuild |-> Len(n), scan |-> Len(n), copy |-> 0, bound |-> Bound(onScreen, n)]
    /\ UNCHANGED <<memo, floor>>

\* Design a: rebuild from the first row of the floor's step; reuse below it.
\* A memo of another width, or none at all, rebuilds everything. Mutant
\* "memo-ignores-width" reuses a memo of another width.
PrepareA(s, n, c, e) ==
    LET m == memo[MemoSlot(s)]
        sizeOk == m.valid /\ Len(m.outs) <= Len(n)
        widthOk == m.cols = c \/ Mutant = "memo-ignores-width"
        f == IF sizeOk /\ widthOk THEN Min(floor[s], Len(m.outs) + 1) ELSE 1
        \* Model text between calls can put the cache boundary inside their
        \* group. Reusing the header before that cut leaves its old members.
        start == IF f > Len(n) THEN Len(n) + 1
                 ELSE IF Mutant = "split-group" THEN f ELSE GroupStart(n, f)
        new == [i \in 1..Len(n) |-> IF i < start THEN m.outs[i] ELSE Out(n, i, c, e)]
    IN /\ screen' = new
       /\ memo' = [memo EXCEPT ![MemoSlot(s)] = [outs |-> new, keys |-> <<>>, cols |-> c, valid |-> TRUE]]
       /\ floor' = [floor EXCEPT ![s] = Clean]
       \* Design ashadow's frozen prefix key still hashes every row.
       /\ work' = [rebuild |-> Len(n) + 1 - start,
                   scan |-> IF Design = "ashadow" THEN Len(n) ELSE 0,
                   copy |-> 0, bound |-> Bound(s, n)]

\* Design b: key every row; rebuild the rows whose key changed.
PrepareB(s, n, c, e) ==
    LET m == memo[s]
        same(i) == m.valid /\ i <= Len(m.keys) /\ m.keys[i] = Key(n, i, c, e)
        new == [i \in 1..Len(n) |-> IF same(i) THEN m.outs[i] ELSE Out(n, i, c, e)]
    IN /\ screen' = new
       /\ memo' = [memo EXCEPT ![s] = [outs |-> new,
                     keys |-> [i \in 1..Len(n) |-> Key(n, i, c, e)], cols |-> c, valid |-> TRUE]]
       /\ work' = [rebuild |-> Cardinality({i \in 1..Len(n) : ~same(i)}),
                   scan |-> Len(n), copy |-> 0, bound |-> Bound(s, n)]
       /\ UNCHANGED floor

\* The rows the frame after a resize writes: the whole history, rebuilt or
\* reused from a memo of the same width. Mutant "resize-live-only" writes
\* only the live step's rows, as a frame that leaves the rest in scrollback
\* at the old width does.
RowsWritten ==
    IF reprint # "due" THEN reprint
    ELSE IF Mutant = "resize-live-only" THEN "part"
    ELSE "all"

Prepare ==
    /\ pending = NoMutation
    /\ ~prepared
    /\ LET s == onScreen
           n == notes[s]
       IN /\ CASE Design = "current" -> PrepareCurrent(n, cols, ended[s])
               [] Floored -> PrepareA(s, n, cols, ended[s])
               [] Design \in {"b", "bshadow"} -> PrepareB(s, n, cols, ended[s])
          /\ reprint' = RowsWritten
    /\ prepared' = TRUE
    /\ touched' = [touched EXCEPT ![onScreen] = NoTouch]
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, pending, exempt>>

-----------------------------------------------------------------------------

Next ==
    \/ \E s \in Slots, v \in Vals : Begin(s, "append", Len(notes[s]) + 1, v)
    \/ \E s \in Slots, i \in 1..MaxItems, v \in Vals : Begin(s, "live", i, v)
    \/ Class = "nonideal" /\ \E s \in Slots, i \in 1..MaxItems, v \in Vals : Begin(s, "old", i, v)
    \/ Reserve \/ Commit \/ Fail \/ ShadowPrepare
    \/ \E s \in Slots : NewStep(s)
    \/ Class = "nonideal" /\ \E s \in Slots : TurnEnd(s)
    \/ StreamWord
    \/ Class = "nonideal" /\ Resize
    \/ Class = "nonideal" /\ Swap
    \/ Prepare

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Requirements.

TypeOK ==
    /\ onScreen \in Slots
    /\ cols \in ColsSet
    /\ \A s \in Slots : Len(notes[s]) <= MaxItems
    /\ reprint \in {"none", "due", "all", "part"}

\* The rows shown are byte-identical to a full render.
ShownMatchesFull ==
    prepared => screen = Full(notes[onScreen], cols, ended[onScreen])

\* A failed allocation never leaves a mutation half-applied.
Atomic ==
    pending = NoMutation =>
        \A s \in Slots : \A i \in DOMAIN notes[s] : notes[s][i].val = notes[s][i].det

\* A resize writes the whole history again, once.
ResizeReprints == reprint # "part"

\* Per preparation, rows rebuilt stay within what changed since the last
\* one, except once after a rare event.
BoundedRebuild == prepared /\ ~exempt => work.rebuild <= work.bound

\* Per preparation, rows hashed or compared stay within what changed.
BoundedScan == prepared /\ ~exempt => work.scan <= work.bound

\* Per mutation, rows copied stay within one live step.
BoundedCopy == work.copy <= StepCap
=============================================================================
