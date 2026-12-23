--------------------------- MODULE StagedPreview ----------------------------
\* Abstract model of the response-language gate during streaming:
\*   - While `gate = "staging"`, StreamChunkContext buffers incoming lines in
\*     `rawLines` without emitting any provisional preview to `assistant_tail`
\*     (`UnacceptedNeverShown`, UI-3.6: text that may still be rejected is never
\*     drawn on screen).
\*   - On `GateAccept` (including past the 4 KiB probe threshold), every buffered
\*     line commits atomically in order (`AcceptMatchesAuthoritative`).
\*   - On `GateReject` or `Cancel`, nothing was drawn on screen, nothing commits
\*     to the notebook or history, and retries start cleanly with zero stale
\*     lines (`NoRejectedCommit`, `NoStalePrefixAcrossRetry`, `StagedNeverInHistory`).
\*
\* Separate from StreamTail.tla so S1 owns TUI pacing changes without conflict.
\* RULES.md R7.2 requires this model and its planted mutants.
EXTENDS Naturals, Sequences

CONSTANTS Variant, MaxLines, Threshold, MaxAttempts

VARIABLES
    attempt,          \* current attempt number (1..MaxAttempts)
    gate,             \* "staging", "accepted", "rejected", "cancelled"
    rawLines,         \* completed lines buffered in this attempt
    openWords,        \* open-line words buffered in this attempt (0..2)
    Q,                \* FIFO of queued preview updates (always empty in design)
    committed,        \* TranscriptRuntime.notebook.entries (authoritative only)
    stagedPrefix,     \* TranscriptRuntime.assistant_tail[0] (always empty in design)
    openTail,         \* TranscriptRuntime.assistant_tail[1..] (always 0 in design)
    history,          \* rows scrolled into native terminal scrollback
    rejectedAttempts  \* set of attempts whose candidates were rejected

vars == << attempt, gate, rawLines, openWords, Q, committed,
           stagedPrefix, openTail, history, rejectedAttempts >>

Line(a, l) == [a |-> a, l |-> l]

ApplyEntry(pref, entry) ==
    LET nextPref ==
            IF entry.mode = "replace" THEN <<>>
            ELSE IF entry.mode = "staged_start" THEN entry.delta
            ELSE pref \o entry.delta
    IN [prefix |-> nextPref, open |-> entry.open]

RECURSIVE FoldEntries(_, _)
FoldEntries(pref, seq) ==
    IF seq = <<>> THEN [prefix |-> pref, open |-> 0]
    ELSE LET step == ApplyEntry(pref, Head(seq))
         IN IF Tail(seq) = <<>> THEN step
            ELSE FoldEntries(step.prefix, Tail(seq))

Init ==
    /\ attempt = 1
    /\ gate = "staging"
    /\ rawLines = <<>>
    /\ openWords = 0
    /\ Q = <<>>
    /\ committed = <<>>
    /\ stagedPrefix = <<>>
    /\ openTail = 0
    /\ history = 0
    /\ rejectedAttempts = {}

ReceiveLine ==
    /\ gate = "staging"
    /\ openWords = 0
    /\ Len(rawLines) < MaxLines
    /\ LET nextLine == Line(attempt, Len(rawLines) + 1)
           raw2 == Append(rawLines, nextLine)
       IN /\ rawLines' = raw2
          /\ IF Variant = "mutant_preview_while_staging"
             THEN Q' = Append(Q, [mode |-> "staged_extend", delta |-> << nextLine >>, open |-> 0])
             ELSE UNCHANGED Q
    /\ UNCHANGED << attempt, gate, openWords, committed, stagedPrefix, openTail, history, rejectedAttempts >>

ReceiveOpenWord ==
    /\ gate = "staging"
    /\ openWords < 2
    /\ LET nextOpen == openWords + 1
       IN /\ openWords' = nextOpen
          /\ IF Variant = "mutant_preview_while_staging"
             THEN Q' = Append(Q, [mode |-> "staged_extend", delta |-> <<>>, open |-> nextOpen])
             ELSE UNCHANGED Q
    /\ UNCHANGED << attempt, gate, rawLines, committed, stagedPrefix, openTail, history, rejectedAttempts >>

Apply ==
    /\ Q /= <<>>
    /\ \E k \in 1..Len(Q) :
        LET applied == FoldEntries(stagedPrefix, SubSeq(Q, 1, k))
        IN /\ stagedPrefix' = applied.prefix
           /\ openTail' = applied.open
           /\ Q' = SubSeq(Q, k + 1, Len(Q))
    /\ UNCHANGED << attempt, gate, rawLines, openWords, committed, history, rejectedAttempts >>

GateAccept ==
    /\ gate = "staging"
    /\ Len(rawLines) > 0
    /\ gate' = "accepted"
    /\ committed' =
        IF Variant = "mutant_trim_visible" /\ Len(rawLines) > Threshold
        THEN SubSeq(rawLines, Len(rawLines) - Threshold + 1, Len(rawLines))
        ELSE rawLines
    /\ stagedPrefix' = <<>>
    /\ openTail' = 0
    /\ Q' = <<>>
    /\ UNCHANGED << attempt, rawLines, openWords, history, rejectedAttempts >>

GateReject ==
    /\ gate = "staging"
    /\ Len(rawLines) > 0
    /\ gate' = "rejected"
    /\ rejectedAttempts' = rejectedAttempts \cup {attempt}
    /\ IF Variant = "mutant_reject_commits"
       THEN /\ committed' = rawLines
            /\ rawLines' = <<>>
            /\ openWords' = 0
            /\ stagedPrefix' = <<>>
            /\ openTail' = 0
            /\ Q' = <<>>
       ELSE IF Variant = "mutant_stale_retry"
       THEN /\ UNCHANGED << rawLines, openWords, committed, stagedPrefix, openTail, Q >>
       ELSE /\ rawLines' = <<>>
            /\ openWords' = 0
            /\ stagedPrefix' = <<>>
            /\ openTail' = 0
            /\ Q' = <<>>
            /\ UNCHANGED << committed >>
    /\ UNCHANGED << attempt, history >>

Retry ==
    /\ gate = "rejected"
    /\ attempt < MaxAttempts
    /\ attempt' = attempt + 1
    /\ gate' = "staging"
    /\ IF Variant = "mutant_stale_retry"
       THEN UNCHANGED << rawLines, openWords >>
       ELSE /\ rawLines' = <<>>
            /\ openWords' = 0
    /\ UNCHANGED << Q, committed, stagedPrefix, openTail, history, rejectedAttempts >>

Cancel ==
    /\ gate = "staging"
    /\ (Len(rawLines) > 0 \/ openWords > 0)
    /\ gate' = "cancelled"
    /\ committed' = rawLines
    /\ stagedPrefix' = <<>>
    /\ openTail' = 0
    /\ Q' = <<>>
    /\ UNCHANGED << attempt, rawLines, openWords, history, rejectedAttempts >>

CancelRejected ==
    /\ gate = "staging"
    /\ (Len(rawLines) > 0 \/ openWords > 0)
    /\ gate' = "cancelled"
    /\ rejectedAttempts' = rejectedAttempts \cup {attempt}
    /\ committed' = <<>>
    /\ stagedPrefix' = <<>>
    /\ openTail' = 0
    /\ Q' = <<>>
    /\ UNCHANGED << attempt, rawLines, openWords, history >>

ScrollToHistory ==
    /\ history < IF Variant = "mutant_staged_history"
                 THEN Len(committed) + Len(rawLines)
                 ELSE Len(committed)
    /\ history' = history + 1
    /\ UNCHANGED << attempt, gate, rawLines, openWords, Q, committed,
                    stagedPrefix, openTail, rejectedAttempts >>

Done ==
    /\ Q = <<>>
    /\ gate \in {"accepted", "cancelled"} \/ (gate = "rejected" /\ attempt = MaxAttempts)
    /\ UNCHANGED vars

Next ==
    ReceiveLine \/ ReceiveOpenWord \/ Apply \/ GateAccept \/ GateReject \/ Retry \/ Cancel \/ CancelRejected \/ ScrollToHistory \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ attempt \in 1..MaxAttempts
    /\ gate \in {"staging", "accepted", "rejected", "cancelled"}
    /\ openWords \in 0..2
    /\ openTail \in 0..2
    /\ history \in Nat

UnacceptedNeverShown ==
    gate \in {"staging", "rejected"} =>
        /\ stagedPrefix = <<>>
        /\ openTail = 0
        /\ Q = <<>>

StagedNeverInHistory ==
    gate = "staging" => history = 0

NoRejectedCommit ==
    \A i \in 1..Len(committed) : committed[i].a \notin rejectedAttempts

NoStalePrefixAcrossRetry ==
    gate = "staging" =>
        /\ \A i \in 1..Len(rawLines) : rawLines[i].a = attempt
        /\ \A i \in 1..Len(stagedPrefix) : stagedPrefix[i].a = attempt

AcceptMatchesAuthoritative ==
    (gate = "accepted" /\ Q = <<>>) => (committed = rawLines /\ stagedPrefix = <<>> /\ openTail = 0)

CancelRetainsOnceNoStale ==
    gate = "cancelled" =>
        /\ stagedPrefix = <<>>
        /\ openTail = 0
        /\ Q = <<>>
        /\ \A i, j \in 1..Len(committed) : i /= j => committed[i] /= committed[j]

=============================================================================
