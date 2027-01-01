-------------------------- MODULE BlockHandoffTrace --------------------------
\* Trace validator for real fx runs of oversized table/code block handoff
\* (tests/tla/drivers/assistant_stream/block-handoff.test.ts).
\*
\* Observed is a sequence of frame records:
\*   [kind |-> "open", preview |-> Nat, maxRows |-> Nat, hasPrior |-> BOOLEAN]
\*   [kind |-> "handoff", committed |-> Nat, hasBlock |-> BOOLEAN]
\*   [kind |-> "final", historyRows |-> Seq(Nat), screenRows |-> Seq(Nat), expectedRows |-> Nat]
\*
\* TLC accepts the trace iff NotAllMatched is violated without first violating
\* TracePreviewFitsArea, TracePausedStaysPaused, TraceAtomicHandoffNoBlank, or
\* TraceHistoryExactlyOnce.
EXTENDS Naturals, Sequences, BlockHandoffTraceObserved

VARIABLES
    idx,
    seenBlock,
    paused,
    frozenPreview,
    blankHandoff,
    overflowed,
    unpaused,
    historyBad

vars == << idx, seenBlock, paused, frozenPreview, blankHandoff, overflowed, unpaused, historyBad >>

RangeSeq(a, b) == IF a > b THEN <<>> ELSE [i \in 1..(b - a + 1) |-> a + i - 1]

TraceInit ==
    /\ idx = 1
    /\ seenBlock = FALSE
    /\ paused = FALSE
    /\ frozenPreview = 0
    /\ blankHandoff = FALSE
    /\ overflowed = FALSE
    /\ unpaused = FALSE
    /\ historyBad = FALSE

Step ==
    /\ idx <= Len(Observed)
    /\ LET ev == Observed[idx]
       IN IF ev.kind = "open"
          THEN /\ overflowed' = (overflowed \/ (ev.preview > ev.maxRows))
               /\ IF ~paused /\ ev.paused
                  THEN /\ paused' = TRUE
                       /\ frozenPreview' = ev.preview
                       /\ unpaused' = unpaused
                  ELSE IF paused
                  THEN /\ paused' = TRUE
                       /\ unpaused' = (unpaused \/ ev.preview > frozenPreview)
                       /\ frozenPreview' = IF ev.preview < frozenPreview THEN ev.preview ELSE frozenPreview
                  ELSE /\ paused' = FALSE
                       /\ frozenPreview' = ev.preview
                       /\ unpaused' = unpaused
               /\ seenBlock' = (seenBlock \/ ev.preview > 0)
               /\ blankHandoff' = (blankHandoff \/ (seenBlock /\ ev.preview = 0 /\ (ev.maxRows >= 4 \/ ~ev.hasPrior)))
               /\ UNCHANGED historyBad
          ELSE IF ev.kind = "handoff"
          THEN /\ blankHandoff' = (blankHandoff \/ (seenBlock /\ ~ev.hasBlock))
               /\ seenBlock' = (seenBlock \/ ev.hasBlock)
               /\ UNCHANGED << paused, frozenPreview, overflowed, unpaused, historyBad >>
          ELSE \* "final"
               /\ historyBad' = (historyBad \/ (ev.historyRows \o ev.screenRows /= RangeSeq(1, ev.expectedRows)))
               /\ UNCHANGED << seenBlock, paused, frozenPreview, blankHandoff, overflowed, unpaused >>
    /\ idx' = idx + 1

TraceDone ==
    /\ idx > Len(Observed)
    /\ UNCHANGED vars

TraceNext == Step \/ TraceDone

TraceSpec == TraceInit /\ [][TraceNext]_vars

TracePreviewFitsArea == ~overflowed
TracePausedStaysPaused == ~unpaused
TraceAtomicHandoffNoBlank == ~blankHandoff
TraceHistoryExactlyOnce == ~historyBad

\* Sentinel: violated once every observed frame has been validated cleanly.
NotAllMatched == idx <= Len(Observed)

=============================================================================
