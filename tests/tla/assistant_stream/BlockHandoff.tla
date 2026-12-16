---------------------------- MODULE BlockHandoff ----------------------------
\* Abstract model of oversized table and code block preview pausing and atomic
\* handoff to terminal history.
\*
\* Isolated from StreamTail.tla's pacing state machine so pacing changes and
\* oversized-block changes remain independent. RULES.md R7.2 asks for this model.
\*
\* Variants:
\*   "design"                   Pause only the overflowing block at its last
\*                              preview that fit (or omit if the first update
\*                              already overflows, keeping prior text visible).
\*                              Stay paused across resize until closure, EOF,
\*                              failure, or cancel; then hand off atomically
\*                              with each received row in history+screen once.
\*   "mutant_blank_handoff"     Clears the tail preview one frame before the
\*                              committed block paints (breaks AtomicHandoffNoBlank).
\*   "mutant_duplicate_history" Allows open preview rows to scroll into history
\*                              before commit (breaks HistoryExactlyOnce).
\*   "mutant_overflow_scrolls"  Updates the open preview past areaRows as main
\*                              did before preview pausing (breaks PreviewFitsArea).
\*   "mutant_unpause_on_resize" Unpauses a paused block when the terminal grows
\*                              (breaks PausedStaysPaused).
\*   "mutant_blank_shrink"      Drops the paused preview to 0 when the terminal
\*                              shrinks instead of keeping a fitting portion
\*                              (breaks ShrinkKeepsFittingPreview).
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Variant, MinArea, MaxArea, MaxBlockRows, GapRows, MaxResizes

VARIABLES
    areaRows,       \* current reply area height above footer & status rows
    received,       \* block rows received so far (0..MaxBlockRows)
    paused,         \* TRUE once the block overflowed areaRows
    previewRows,    \* rows rendered in the live tail preview (0 = omitted)
    committedBlock, \* rows committed to the transcript (0..MaxBlockRows)
    history,        \* sequence of rows evicted into terminal scrollback
    screenBlock,    \* sequence of committed block rows shown on screen
    phase,          \* "open", "handoff_blank", "closed", "cancelled", "failed"
    priorVisible,   \* TRUE while prior committed text stays visible
    seenPreview,    \* TRUE once any non-empty preview rendered
    resizes         \* resize count so far (0..MaxResizes)

vars == << areaRows, received, paused, previewRows, committedBlock, history,
           screenBlock, phase, priorVisible, seenPreview, resizes >>

RangeSeq(a, b) == IF a > b THEN <<>> ELSE [i \in 1..(b - a + 1) |-> a + i - 1]
Max(a, b) == IF a >= b THEN a ELSE b
Min(a, b) == IF a <= b THEN a ELSE b

Init ==
    /\ areaRows \in MinArea..MaxArea
    /\ received = 0
    /\ paused = FALSE
    /\ previewRows = 0
    /\ committedBlock = 0
    /\ history = <<>>
    /\ screenBlock = <<>>
    /\ phase = "open"
    /\ priorVisible = TRUE
    /\ seenPreview = FALSE
    /\ resizes = 0

\* Receive 1..(MaxBlockRows - received) new rows (individual or burst).
ReceiveBurst ==
    /\ phase = "open"
    /\ received < MaxBlockRows
    /\ \E k \in 1..(MaxBlockRows - received) :
        LET next == received + k
            fits == GapRows + next <= areaRows
        IN /\ received' = next
           /\ IF Variant = "mutant_overflow_scrolls"
              THEN /\ paused' = FALSE
                   /\ previewRows' = next
                   /\ seenPreview' = TRUE
                   /\ UNCHANGED << history, priorVisible >>
              ELSE IF ~paused /\ fits
              THEN /\ paused' = FALSE
                   /\ previewRows' = next
                   /\ seenPreview' = TRUE
                   /\ UNCHANGED << history, priorVisible >>
              ELSE IF ~paused /\ ~fits
              THEN /\ paused' = TRUE
                   /\ previewRows' = previewRows
                   /\ seenPreview' = seenPreview
                   /\ history' = IF Variant = "mutant_duplicate_history" /\ previewRows > 0
                                 THEN history \o RangeSeq(1, previewRows)
                                 ELSE history
                   /\ priorVisible' = IF previewRows = 0 THEN TRUE ELSE priorVisible
              ELSE /\ paused' = TRUE
                   /\ previewRows' = previewRows
                   /\ seenPreview' = seenPreview
                   /\ history' = IF Variant = "mutant_duplicate_history" /\ previewRows > 0
                                 THEN history \o RangeSeq(1, previewRows)
                                 ELSE history
                   /\ UNCHANGED priorVisible
    /\ UNCHANGED << areaRows, committedBlock, screenBlock, phase, resizes >>

\* Terminal resize while block is still open.
Resize ==
    /\ phase = "open"
    /\ resizes < MaxResizes
    /\ \E nextArea \in (MinArea..MaxArea) \ {areaRows} :
        /\ areaRows' = nextArea
        /\ resizes' = resizes + 1
        /\ IF Variant = "mutant_unpause_on_resize" /\ paused /\ received > 0 /\ GapRows + received <= nextArea
           THEN /\ paused' = FALSE
                /\ previewRows' = received
                /\ seenPreview' = TRUE
           ELSE IF Variant = "mutant_blank_shrink" /\ previewRows > 0 /\ GapRows + previewRows > nextArea
           THEN /\ paused' = TRUE
                /\ previewRows' = 0
                /\ UNCHANGED seenPreview
           ELSE IF paused
           THEN /\ paused' = TRUE
                /\ previewRows' = IF previewRows > 0
                                  THEN Min(previewRows, Max(0, nextArea - GapRows))
                                  ELSE 0
                /\ UNCHANGED seenPreview
           ELSE IF previewRows > 0 /\ GapRows + previewRows > nextArea
           THEN /\ paused' = TRUE
                /\ previewRows' = Min(previewRows, Max(0, nextArea - GapRows))
                /\ UNCHANGED seenPreview
           ELSE /\ UNCHANGED << paused, previewRows, seenPreview >>
    /\ UNCHANGED << received, committedBlock, history, screenBlock, phase, priorVisible >>

\* Closure, unclosed EOF, failure, or Esc cancellation hands off received rows.
CloseOrEnd ==
    /\ phase = "open"
    /\ received > 0
    /\ \E outcome \in {"closed", "cancelled", "failed"} :
        IF Variant = "mutant_blank_handoff" /\ seenPreview
        THEN /\ phase' = "handoff_blank"
             /\ previewRows' = 0
             /\ paused' = FALSE
             /\ committedBlock' = 0
             /\ screenBlock' = <<>>
             /\ UNCHANGED << areaRows, received, history, priorVisible, seenPreview, resizes >>
        ELSE LET evicted == Max(0, received - areaRows)
                 histRows == RangeSeq(1, evicted)
                 visRows == RangeSeq(evicted + 1, received)
             IN /\ phase' = outcome
                /\ paused' = FALSE
                /\ previewRows' = 0
                /\ committedBlock' = received
                /\ history' = history \o <<0>> \o histRows
                /\ screenBlock' = visRows
                /\ priorVisible' = TRUE
                /\ UNCHANGED << areaRows, received, seenPreview, resizes >>

\* Second frame of the buggy non-atomic handoff mutant.
FinishBlankHandoff ==
    /\ Variant = "mutant_blank_handoff"
    /\ phase = "handoff_blank"
    /\ LET evicted == Max(0, received - areaRows)
           histRows == RangeSeq(1, evicted)
           visRows == RangeSeq(evicted + 1, received)
       IN /\ phase' = "closed"
          /\ committedBlock' = received
          /\ history' = history \o <<0>> \o histRows
          /\ screenBlock' = visRows
          /\ priorVisible' = TRUE
    /\ UNCHANGED << areaRows, received, paused, previewRows, seenPreview, resizes >>

Done ==
    /\ phase \in {"closed", "cancelled", "failed"}
    /\ UNCHANGED vars

Next == ReceiveBurst \/ Resize \/ CloseOrEnd \/ FinishBlankHandoff \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ areaRows \in MinArea..MaxArea
    /\ received \in 0..MaxBlockRows
    /\ paused \in BOOLEAN
    /\ previewRows \in 0..MaxBlockRows
    /\ committedBlock \in 0..MaxBlockRows
    /\ phase \in {"open", "handoff_blank", "closed", "cancelled", "failed"}
    /\ priorVisible \in BOOLEAN
    /\ seenPreview \in BOOLEAN
    /\ resizes \in 0..MaxResizes

\* 1. While open, any rendered preview fits within areaRows including spacing.
PreviewFitsArea ==
    (phase = "open" /\ previewRows > 0) => (GapRows + previewRows <= areaRows)

\* 2. Once paused, the block stays paused and never grows until closure/end.
PausedStaysPaused ==
    [][ (phase = "open" /\ phase' = "open" /\ paused) => (paused' /\ previewRows' <= previewRows) ]_vars

\* 3. When the first update overflows (preview omitted), prior text remains visible.
PriorTextPreserved ==
    (phase = "open" /\ received > 0 /\ previewRows = 0) => priorVisible

\* 4. Handoff from live preview to committed block never passes through a blank frame.
AtomicHandoffNoBlank ==
    /\ phase /= "handoff_blank"
    /\ (phase \in {"closed", "cancelled", "failed"} => committedBlock = received)

\* 4b. Once a preview has been shown, shrinking keeps a fitting portion visible
\*     whenever at least one block row fits (never drops to a blank frame).
ShrinkKeepsFittingPreview ==
    (phase = "open" /\ seenPreview /\ areaRows > GapRows) => (previewRows > 0)

\* 5. No block row enters scrollback while open; at end, history + screen has
\*    each received row 1..received in order, exactly once.
BlockRowsOf(seq) == SelectSeq(seq, LAMBDA x : x > 0)

HistoryExactlyOnce ==
    IF phase = "open"
    THEN BlockRowsOf(history) = <<>>
    ELSE IF phase \in {"closed", "cancelled", "failed"}
    THEN BlockRowsOf(history) \o screenBlock = RangeSeq(1, received)
    ELSE TRUE

=============================================================================
