------------------------ MODULE IncrementalTranscript ------------------------
\* How the TUI transcript turns its content into the rows it shows, and what
\* each event costs. The content is a notebook per transcript (the main one
\* and a subagent's, `TranscriptRuntime.swapSlot`): entries, each with the
\* tool detail its row reads, in steps; only the last step is live. A row's
\* output reads its own entry and detail, every member of its step (a tool
\* group's header counts them), whether a later step has a call (a group
\* the model may still add to shows no check mark,
\* `tool_group_projection.zig` `groupStaysOpen`), the width, and whether the
\* turn ended (the turn's end marks unfinished rows cancelled).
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
\*   Begin..Commit   one store mutation (`store.zig`): edits, pruning, and
\*                   rewrites use a shadow copy of the notebook
\*                   (`cloneMutationState`) that is swapped in, command
\*                   output writes apply in place (`command_output_runtime.zig`),
\*                   and a plain clean recorded append with a valid committed
\*                   flow applies in place after reserving and rolls back
\*                   what it changed when an allocation fails
\*                   (`writeRecordedTranscriptAppendInPlace`), as design a's
\*                   does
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
\*   "ashadow-append" design ashadow whose plain appends apply in place and
\*              reserve before applying; edits still use the shadow copy.
\*              Mutant "append-writes-before-reserve" applies the entry
\*              before its reservation, which a failed allocation leaves
\*              visible and Atomic catches.
\*   "b"        each preparation keys every row by its content and reuses a
\*              row whose key did not change. Mutations reserve, then apply
\*              in place.
\*   "bshadow"  design b that keeps today's shadow copies.
\*   "c"        design ashadow with two floors. A command output row reads
\*              only its own output and the width, never its step's group,
\*              and no group header reads it (`tool_group_projection.zig`
\*              hides every command output entry and reads output from the
\*              details). A write to such a row, or one appended, notes only
\*              the row floor (`derived.noteRows`); every other write notes
\*              the group floor too. With the group floor clean a
\*              preparation rebuilds only the rows from the row floor, with
\*              no widening to the group's start; the code then rebuilds no
\*              projection and refreshes only the overrides from there.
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
          pending, work, exempt, prepared, reprint, touched, rowFloor,
          rowTouched, tail

vars == <<notes, ended, steps, onScreen, cols, screen, memo, floor,
          pending, work, exempt, prepared, reprint, touched, rowFloor,
          rowTouched, tail>>

\* `touched[s]`: the first step a write reached since slot s last prepared,
\* and `rowTouched[s]` the first row. `rowFloor[s]`: design c's row floor;
\* `floor[s]` is then its group floor.
\* `exempt`: a rare event came since the last preparation, so the next one
\* may rebuild the history once. `reprint`: "due" after a resize until a
\* preparation reprints; then "all" or "part" until the next event.

-----------------------------------------------------------------------------
\* What the person must see: the full render of the notebook on screen.

Min(a, b) == IF a < b THEN a ELSE b
GroupVals(n, st) == {n[j].val : j \in {k \in DOMAIN n : n[k].step = st /\ n[k].kind = "tool"}}
\* A call of a later step closes step st's group, and so does the reply
\* the screen shows after the last step from the assistant tail (t). A
\* command's output row belongs to its call and closes nothing, and so does
\* a loose row, which no group holds, such as a subagent's report or a call
\* core has not grouped yet.
Closed(n, st, t) ==
    \/ \E k \in DOMAIN n : n[k].step > st /\ n[k].kind = "tool"
    \/ t /\ \A k \in DOMAIN n : n[k].kind = "tool" => n[k].step <= st
Out(n, i, c, e, t) ==
    IF n[i].kind = "output" THEN <<"output", n[i].out, c>>
    ELSE IF n[i].kind = "loose" THEN <<"loose", c>>
    ELSE <<n[i].val, n[i].det, c, e, GroupVals(n, n[i].step), Closed(n, n[i].step, t)>>
Full(n, c, e, t) == [i \in 1..Len(n) |-> Out(n, i, c, e, t)]
GroupStart(n, i) == CHOOSE j \in 1..i :
    /\ n[j].step = n[i].step
    /\ \A k \in 1..i : n[k].step = n[i].step => j <= k
\* The last call before row f, past the output and loose rows between them
\* (`tool_group_projection.zig` `groupedCallRightBefore`); 0 when none.
\* Mutant "stops-at-loose" stops at a loose row, as a scan that takes a call
\* core did not group for the end of the run does.
CallBefore(n, f) ==
    LET calls == {k \in 1..(f - 1) : n[k].kind = "tool"}
        last == IF calls = {} THEN 0 ELSE CHOOSE k \in calls : \A j \in calls : j <= k
        loose == \E k \in (last + 1)..(f - 1) : n[k].kind = "loose"
    IN IF Mutant = "stops-at-loose" /\ loose THEN 0 ELSE last
\* Where a rebuild from row f starts: the group of the call before f, which
\* reads whether f's call is there (`Closed`), or f's own group when it
\* starts first (`incrementalRebuildStart`). Mutant "skips-closed-group"
\* starts at f's own group, so the group before it keeps its check mark
\* held after a later call closed it.
RebuildStart(n, f) ==
    LET before == CallBefore(n, f) IN
    IF before > 0 /\ Mutant # "skips-closed-group" THEN Min(GroupStart(n, before), GroupStart(n, f))
    ELSE GroupStart(n, f)
LiveCount(s) == Cardinality({i \in DOMAIN notes[s] : notes[s][i].step = steps[s]})

\* Design b's key: every input the row reads. Mutant "key-skips-ended" leaves
\* out the turn's end, as a key that misses a field the render reads.
Key(n, i, c, e, t) ==
    IF Mutant = "key-skips-ended" THEN <<n[i], c, GroupVals(n, n[i].step), Closed(n, n[i].step, t)>>
    ELSE <<n[i], c, e, GroupVals(n, n[i].step), Closed(n, n[i].step, t)>>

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
    /\ rowFloor = [s \in Slots |-> Clean]
    /\ rowTouched = [s \in Slots |-> Clean]
    /\ tail = [s \in Slots |-> FALSE]

\* Every event but a preparation: a rare one starts an exemption; any event
\* after a preparation ends the last one.
ExemptAfter(rare) == rare \/ (exempt /\ ~prepared)
ReprintAfter == IF reprint = "due" THEN "due" ELSE "none"

-----------------------------------------------------------------------------
\* Store mutations. Each writes an entry's value and its tool detail; a
\* failed allocation in between must leave both as they were (`Atomic`).

InPlaceKind(kind) == Design \in {"a", "b"} \/ (Design = "ashadow-append" /\ kind = "append")
Floored == Design \in {"a", "ashadow", "ashadow-append", "c"}

CanEdit(s, i, live) ==
    /\ i \in DOMAIN notes[s]
    /\ notes[s][i].kind = "tool"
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
                   phase |-> IF InPlaceKind(kind) THEN "reserve" ELSE "shadow"]
    \* Today's shadow copies the whole notebook before it changes anything.
    /\ work' = [NoWork EXCEPT !.copy = IF InPlaceKind(kind) THEN 0 ELSE Len(notes[s])]
    /\ exempt' = ExemptAfter(kind = "old")
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, screen, memo, floor, touched,
                   rowFloor, rowTouched, tail>>

\* A write of the value an entry and its detail hold already.
SameValue(m) ==
    /\ m.index \in DOMAIN notes[m.slot]
    /\ notes[m.slot][m.index].val = m.val
    /\ notes[m.slot][m.index].det = m.val

Written(s, i, v, valOnly) ==
    IF i = Len(notes[s]) + 1
    THEN Append(notes[s], [val |-> v, det |-> IF valOnly THEN 0 ELSE v, step |-> steps[s],
                           kind |-> "tool", out |-> 0])
    ELSE [notes[s] EXCEPT ![i] = [@ EXCEPT !.val = v, !.det = IF valOnly THEN @ ELSE v]]

\* Design c's mutant "status-tagged-row": a write to a live row's status
\* notes only the row floor, as a write path that picks the wrong kind does.
StatusTaggedRow(m) == Design = "c" /\ Mutant = "status-tagged-row" /\ m.kind = "live"

\* The floor the store's write path leaves. Mutant "missed-bump" is a write
\* to an older step's row that does not go through it, and mutant
\* "noop-moves-floor" a write that notes a row it leaves as it was.
FloorAfter(m) ==
    IF ~Floored THEN floor
    ELSE IF Mutant = "missed-bump" /\ m.kind = "old" THEN floor
    ELSE IF StatusTaggedRow(m) THEN floor
    ELSE IF SameValue(m) /\ Mutant # "noop-moves-floor" THEN floor
    ELSE [floor EXCEPT ![m.slot] = Min(@, m.index)]

RowFloorAfter(m) ==
    IF StatusTaggedRow(m) /\ ~SameValue(m) THEN [rowFloor EXCEPT ![m.slot] = Min(@, m.index)]
    ELSE rowFloor

RowTouchedAfter(m) ==
    IF SameValue(m) THEN rowTouched ELSE [rowTouched EXCEPT ![m.slot] = Min(@, m.index)]

\* What changed: a write that leaves its row as it was changes nothing. The
\* step of the call before it counts too, since that step reads whether the
\* written row's call is there (`Closed`); the store cannot tell the write
\* that adds a step's first call from one that edits it.
TouchedAfter(m) ==
    LET st == IF m.index \in DOMAIN notes[m.slot] THEN notes[m.slot][m.index].step
              ELSE steps[m.slot]
        call == CallBefore(notes[m.slot], m.index)
        before == IF call > 0 THEN notes[m.slot][call].step ELSE st
    IN IF SameValue(m) THEN touched ELSE [touched EXCEPT ![m.slot] = Min(@, Min(st, before))]

\* The step that cannot fail: a shadow's swap, or an in-place apply whose
\* memory was reserved.
Commit ==
    /\ pending # NoMutation
    /\ pending.phase \in {"shadow", "apply"}
    /\ notes' = [notes EXCEPT ![pending.slot] = Written(pending.slot, pending.index, pending.val, FALSE)]
    /\ floor' = FloorAfter(pending)
    /\ touched' = TouchedAfter(pending)
    /\ rowFloor' = RowFloorAfter(pending)
    /\ rowTouched' = RowTouchedAfter(pending)
    /\ pending' = NoMutation
    /\ prepared' = FALSE
    /\ UNCHANGED <<ended, steps, onScreen, cols, screen, memo, work, exempt,
                   reprint, tail>>

\* Reserve every allocation the mutation needs. Mutant "apply-before-reserve"
\* writes the entry first, as an in-place edit that has not reserved does.
Reserve ==
    /\ pending # NoMutation
    /\ pending.phase = "reserve"
    /\ IF (Mutant = "apply-before-reserve" \/ (Mutant = "append-writes-before-reserve" /\ pending.kind = "append"))
       THEN /\ notes' = [notes EXCEPT ![pending.slot] = Written(pending.slot, pending.index, pending.val, TRUE)]
            /\ floor' = FloorAfter(pending)
            /\ touched' = TouchedAfter(pending)
       ELSE UNCHANGED <<notes, floor, touched, tail>>
    /\ pending' = [pending EXCEPT !.phase = "apply"]
    /\ UNCHANGED <<ended, steps, onScreen, cols, screen, memo, work, exempt,
                   prepared, reprint, rowFloor, rowTouched, tail>>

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
       IN /\ memo' = [memo EXCEPT ![s] = [outs |-> Full(n, cols, ended[s], tail[s]), keys |-> <<>>, cols |-> cols, valid |-> TRUE]]
          /\ floor' = [floor EXCEPT ![s] = Clean]
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, screen, pending, work,
                   exempt, prepared, reprint, touched, rowFloor, rowTouched, tail>>

\* An allocation fails: the shadow's work, or the reservation.
Fail ==
    /\ Class = "nonideal"
    /\ pending # NoMutation
    /\ \/ pending.phase = "shadow"
       \/ pending.phase = "reserve" /\ Mutant # "apply-before-reserve" /\ Mutant # "append-writes-before-reserve"
       \/ pending.phase = "apply" /\ (Mutant = "apply-before-reserve" \/ Mutant = "append-writes-before-reserve")
    /\ pending' = NoMutation
    /\ prepared' = FALSE
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, screen, memo, floor,
                   work, exempt, reprint, touched, rowFloor, rowTouched, tail>>

\* Design c: a command output chunk, which writes a live output row or
\* appends one, in place (`command_output_runtime.zig`). It notes only the
\* row floor; mutant "output-notes-nothing" notes nothing.
OutputWrite(s, kind, i, v) ==
    /\ Design = "c"
    /\ pending = NoMutation
    /\ ~ended[s]
    /\ CASE kind = "append" -> Len(notes[s]) < Cap(s) /\ LiveCount(s) < StepCap /\ i = Len(notes[s]) + 1
         [] kind = "live" -> i \in DOMAIN notes[s] /\ notes[s][i].kind = "output" /\ notes[s][i].step = steps[s]
    /\ LET same == kind = "live" /\ notes[s][i].out = v
           st == steps[s]
       IN /\ notes' = [notes EXCEPT ![s] =
                IF kind = "append"
                THEN Append(@, [val |-> 0, det |-> 0, step |-> st, kind |-> "output", out |-> v])
                ELSE [@ EXCEPT ![i].out = v]]
          /\ rowFloor' = IF same \/ Mutant = "output-notes-nothing" THEN rowFloor
                         ELSE [rowFloor EXCEPT ![s] = Min(@, i)]
          /\ rowTouched' = IF same THEN rowTouched ELSE [rowTouched EXCEPT ![s] = Min(@, i)]
          /\ touched' = IF same THEN touched ELSE [touched EXCEPT ![s] = Min(@, st)]
    /\ exempt' = ExemptAfter(FALSE)
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ work' = NoWork
    /\ UNCHANGED <<ended, steps, onScreen, cols, screen, memo, floor, pending, tail>>

\* Design c: a loose row, which the store appends and notes as any other
\* row. One per notebook shows every case: a second one adds none.
LooseAppend(s) ==
    /\ Design = "c"
    /\ pending = NoMutation
    /\ ~ended[s]
    /\ Len(notes[s]) < Cap(s)
    /\ LiveCount(s) < StepCap
    /\ \A k \in DOMAIN notes[s] : notes[s][k].kind # "loose"
    /\ LET i == Len(notes[s]) + 1
           st == steps[s]
           call == CallBefore(notes[s], i)
           before == IF call > 0 THEN notes[s][call].step ELSE st
       IN /\ notes' = [notes EXCEPT ![s] = Append(@, [val |-> 0, det |-> 0, step |-> st, kind |-> "loose", out |-> 0])]
          /\ floor' = [floor EXCEPT ![s] = Min(@, i)]
          /\ touched' = [touched EXCEPT ![s] = Min(@, Min(st, before))]
          /\ rowTouched' = [rowTouched EXCEPT ![s] = Min(@, i)]
    /\ exempt' = ExemptAfter(FALSE)
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ work' = NoWork
    /\ UNCHANGED <<ended, steps, onScreen, cols, screen, memo, pending, rowFloor, tail>>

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
    /\ UNCHANGED <<notes, ended, onScreen, cols, screen, memo, floor, pending, touched,
                   rowFloor, rowTouched, tail>>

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
    /\ UNCHANGED <<notes, steps, onScreen, cols, screen, memo, pending, touched,
                   rowFloor, rowTouched, tail>>

\* A streamed word: only the assistant tail changes, never the notebook. Its
\* coming or going closes or opens the group the rows end with, past output
\* and loose rows, so the store notes the last row (`store.zig`
\* `noteTailShownChange`, `endsInGroupedCall`); mutant "tail-notes-nothing"
\* notes nothing.
StreamWord(s, shown) ==
    /\ pending = NoMutation
    /\ tail' = [tail EXCEPT ![s] = shown]
    /\ LET n == notes[s]
           changed == tail[s] # shown /\ CallBefore(n, Len(n) + 1) > 0
       IN /\ floor' = IF changed /\ Floored /\ Mutant # "tail-notes-nothing"
                      THEN [floor EXCEPT ![s] = Min(@, Len(n))] ELSE floor
          \* The rebuild from the last row starts at the call before it
          \* (`RebuildStart`), so that call's step counts as touched too.
          /\ touched' = IF ~changed THEN touched
                        ELSE LET last == n[Len(n)].step
                                 call == CallBefore(n, Len(n))
                             IN [touched EXCEPT ![s] = Min(@, IF call > 0 THEN Min(last, n[call].step) ELSE last)]
    /\ exempt' = ExemptAfter(FALSE)
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ work' = NoWork
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, screen, memo,
                   pending, rowFloor, rowTouched>>

Resize ==
    /\ pending = NoMutation
    /\ cols' \in ColsSet \ {cols}
    /\ reprint' = "due"
    /\ exempt' = TRUE
    /\ prepared' = FALSE
    /\ work' = NoWork
    /\ UNCHANGED <<notes, ended, steps, onScreen, screen, memo, floor, pending, touched,
                   rowFloor, rowTouched, tail>>

\* The person opens the other agent's screen.
Swap ==
    /\ pending = NoMutation
    /\ onScreen' = 3 - onScreen
    /\ exempt' = TRUE
    /\ prepared' = FALSE
    /\ reprint' = ReprintAfter
    /\ work' = NoWork
    /\ UNCHANGED <<notes, ended, steps, cols, screen, memo, floor, pending, touched,
                   rowFloor, rowTouched, tail>>

-----------------------------------------------------------------------------
\* One preparation of the notebook on screen. `Bound` is what changed: the
\* rows from the first step a write reached since the last preparation.

Bound(s, n) == Cardinality({i \in DOMAIN n : n[i].step >= touched[s]})

PrepareCurrent(n, c, e, t) ==
    /\ screen' = Full(n, c, e, t)
    /\ work' = [rebuild |-> Len(n), scan |-> Len(n), copy |-> 0, bound |-> Bound(onScreen, n)]
    /\ UNCHANGED <<memo, floor, rowFloor, tail>>

\* Design a: rebuild from the first row of the floor's step; reuse below it.
\* A memo of another width, or none at all, rebuilds everything. Mutant
\* "memo-ignores-width" reuses a memo of another width.
PrepareA(s, n, c, e, t) ==
    LET m == memo[MemoSlot(s)]
        sizeOk == m.valid /\ Len(m.outs) <= Len(n)
        widthOk == m.cols = c \/ Mutant = "memo-ignores-width"
        f == IF sizeOk /\ widthOk THEN Min(floor[s], Len(m.outs) + 1) ELSE 1
        \* Model text between calls can put the cache boundary inside their
        \* group. Reusing the header before that cut leaves its old members.
        start == IF f > Len(n) THEN Len(n) + 1
                 ELSE IF Mutant = "split-group" THEN f ELSE RebuildStart(n, f)
        new == [i \in 1..Len(n) |-> IF i < start THEN m.outs[i] ELSE Out(n, i, c, e, t)]
    IN /\ screen' = new
       /\ memo' = [memo EXCEPT ![MemoSlot(s)] = [outs |-> new, keys |-> <<>>, cols |-> c, valid |-> TRUE]]
       /\ floor' = [floor EXCEPT ![s] = Clean]
       \* Design ashadow's frozen prefix key still hashes every row.
       /\ work' = [rebuild |-> Len(n) + 1 - start,
                   scan |-> IF Design \in {"ashadow", "ashadow-append"} THEN Len(n) ELSE 0,
                   copy |-> 0, bound |-> Bound(s, n)]
       /\ UNCHANGED rowFloor

\* Design c: with the group floor clean, rebuild the rows from the row floor
\* and reuse every row before it, the group's header included; any other
\* write rebuilds as design a does, from the lower floor's group start. Its
\* bound is then the rows from the first row a write reached. Mutant
\* "row-widens-to-group" widens the rows-only rebuild to the group's start,
\* as the running step's boundary and the widening do today.
RowsOnlyC(s, n, c, fl) == memo[s].valid /\ Len(memo[s].outs) <= Len(n) /\ memo[s].cols = c /\ fl = Clean
StartC(s, n, c, fl, rfl) ==
    LET m == memo[s]
        ok == m.valid /\ Len(m.outs) <= Len(n) /\ m.cols = c
        f == IF ok THEN Min(Min(fl, rfl), Len(m.outs) + 1) ELSE 1
    IN IF f > Len(n) THEN Len(n) + 1
       ELSE IF RowsOnlyC(s, n, c, fl) /\ Mutant # "row-widens-to-group" THEN f
       ELSE RebuildStart(n, f)
\* The rows of notebook n with group floor fl and row floor rfl: slot s's
\* memo before the start, and n's own rows from there.
RowsC(s, n, c, e, t, fl, rfl) ==
    LET start == StartC(s, n, c, fl, rfl)
    IN [i \in 1..Len(n) |-> IF i < start THEN memo[s].outs[i] ELSE Out(n, i, c, e, t)]

PrepareC(s, n, c, e, t) ==
    LET rowsOnly == RowsOnlyC(s, n, c, floor[s])
        start == StartC(s, n, c, floor[s], rowFloor[s])
        new == RowsC(s, n, c, e, t, floor[s], rowFloor[s])
        rowBound == IF rowTouched[s] > Len(n) THEN 0 ELSE Len(n) + 1 - rowTouched[s]
    IN /\ screen' = new
       /\ memo' = [memo EXCEPT ![s] = [outs |-> new, keys |-> <<>>, cols |-> c, valid |-> TRUE]]
       /\ floor' = [floor EXCEPT ![s] = Clean]
       /\ rowFloor' = [rowFloor EXCEPT ![s] = Clean]
       \* Its frozen prefix key still hashes every row, as design ashadow's.
       /\ work' = [rebuild |-> Len(n) + 1 - start, scan |-> Len(n), copy |-> 0,
                   bound |-> IF rowsOnly THEN rowBound ELSE Bound(s, n)]

\* Design b: key every row; rebuild the rows whose key changed.
PrepareB(s, n, c, e, t) ==
    LET m == memo[s]
        same(i) == m.valid /\ i <= Len(m.keys) /\ m.keys[i] = Key(n, i, c, e, t)
        new == [i \in 1..Len(n) |-> IF same(i) THEN m.outs[i] ELSE Out(n, i, c, e, t)]
    IN /\ screen' = new
       /\ memo' = [memo EXCEPT ![s] = [outs |-> new,
                     keys |-> [i \in 1..Len(n) |-> Key(n, i, c, e, t)], cols |-> c, valid |-> TRUE]]
       /\ work' = [rebuild |-> Cardinality({i \in 1..Len(n) : ~same(i)}),
                   scan |-> Len(n), copy |-> 0, bound |-> Bound(s, n)]
       /\ UNCHANGED <<floor, rowFloor, tail>>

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
       IN /\ CASE Design = "current" -> PrepareCurrent(n, cols, ended[s], tail[s])
               [] Design = "c" -> PrepareC(s, n, cols, ended[s], tail[s])
               [] Floored -> PrepareA(s, n, cols, ended[s], tail[s])
               [] Design \in {"b", "bshadow"} -> PrepareB(s, n, cols, ended[s], tail[s])
          /\ reprint' = RowsWritten
    /\ prepared' = TRUE
    /\ touched' = [touched EXCEPT ![onScreen] = NoTouch]
    /\ rowTouched' = [rowTouched EXCEPT ![onScreen] = Clean]
    /\ UNCHANGED <<notes, ended, steps, onScreen, cols, pending, exempt, tail>>

-----------------------------------------------------------------------------

\* Design c checks the assistant tail and loose rows only in the ideal class
\* (design-c-ideal.cfg and the mutants that need them). With the rare events
\* as well, design-c.cfg passed 116M states in 20 minutes without an end;
\* without them it ends at 68M.
TailAndLooseChecked == Design # "c" \/ Class = "ideal"

Next ==
    \/ \E s \in Slots, v \in Vals : Begin(s, "append", Len(notes[s]) + 1, v)
    \/ \E s \in Slots, i \in 1..MaxItems, v \in Vals : Begin(s, "live", i, v)
    \/ Class = "nonideal" /\ \E s \in Slots, i \in 1..MaxItems, v \in Vals : Begin(s, "old", i, v)
    \/ Reserve \/ Commit \/ Fail \/ ShadowPrepare
    \* The subagent's notebook adds no loose case the main one lacks.
    \/ TailAndLooseChecked /\ LooseAppend(1)
    \* The subagent's one-row notebook adds no output case the main one lacks.
    \/ \E v \in Vals : OutputWrite(1, "append", Len(notes[1]) + 1, v)
    \/ \E i \in 1..MaxItems, v \in Vals : OutputWrite(1, "live", i, v)
    \/ \E s \in Slots : NewStep(s)
    \/ Class = "nonideal" /\ \E s \in Slots : TurnEnd(s)
    \* The subagent's notebook adds no tail case the main one lacks.
    \/ TailAndLooseChecked /\ \E shown \in BOOLEAN : StreamWord(1, shown)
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
    prepared => screen = Full(notes[onScreen], cols, ended[onScreen], tail[onScreen])

\* Design c: what a pending shadow prepares for its commit, from its source's
\* memo and floors with its own notes (`source_preparation.zig`
\* `takeProjectionFromMemo`), is a full render of what it holds: every test
\* build compares the two (`projection_oracle`). It projects the reply its
\* commit leaves on screen (`replyFollows`). Late output keeps the source's
\* reply until a handoff or turn boundary. Mutant "shadow-drops-tail" projects
\* none, as a shadow that reads its own empty tail does, and so reuses a
\* memo its source built with the reply.
ShadowTail(s) == IF Mutant = "shadow-drops-tail" THEN FALSE ELSE tail[s]
ShadowMatchesFull ==
    Design = "c" /\ pending # NoMutation /\ pending.phase = "shadow" =>
        LET s == pending.slot
            n == Written(s, pending.index, pending.val, FALSE)
            t == ShadowTail(s)
        IN RowsC(s, n, cols, ended[s], t, FloorAfter(pending)[s], RowFloorAfter(pending)[s]) = Full(n, cols, ended[s], t)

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
