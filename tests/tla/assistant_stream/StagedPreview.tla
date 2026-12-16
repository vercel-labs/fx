--------------------------- MODULE StagedPreview ----------------------------
\* Abstract model of incremental staged language-check previews:
\*   - StreamChunkContext emits each completed staged line once as a delta
\*     (`staged_start` on an attempt's first staged update, `staged_extend`
\*     thereafter) and sends only the replaceable open line on open-word chunks.
\*   - TranscriptRuntime folds any skipped queued deltas in order, keeps all
\*     visible staged lines inside `assistant_tail` (never in scrollback history
\*     before accept), resets on accept/reject/retry, and freezes visible rows
\*     once while discarding queued tails on cancel.
\*
\* Separate from StreamTail.tla so S1 owns TUI pacing changes without conflict.
\* RULES.md R7.2 requires this model and its planted mutants.
EXTENDS Naturals, Sequences

CONSTANTS Variant, MaxLines, Threshold, MaxAttempts

VARIABLES
    attempt,          \* current attempt number (1..MaxAttempts)
    gate,             \* "staging", "accepted", "rejected", "cancelled"
    rawLines,         \* completed lines received in this attempt
    openWords,        \* open-line words received in this attempt (0..2)
    stagedStarted,    \* StreamChunkContext.staged_tail_started
    skippedChunks,    \* mutant_throttle only: chunks stalled past Threshold
    Q,                \* FIFO of queued staged tail updates
    committed,        \* TranscriptRuntime.notebook.entries (authoritative or frozen)
    stagedPrefix,     \* TranscriptRuntime.assistant_tail[0] (replaceable staged prefix)
    openTail,         \* TranscriptRuntime.assistant_tail[1..] open words (0..2)
    history,          \* rows scrolled into native terminal scrollback
    rejectedAttempts, \* set of attempts whose candidates were rejected
    queuedLines,      \* Len(rawLines) covered by enqueued updates
    queuedOpen        \* openWords covered by enqueued updates

vars == << attempt, gate, rawLines, openWords, stagedStarted, skippedChunks,
           Q, committed, stagedPrefix, openTail, history, rejectedAttempts,
           queuedLines, queuedOpen >>

Line(a, l) == [a |-> a, l |-> l]

ApplyEntry(pref, entry) ==
    LET nextPref ==
            IF entry.mode = "replace" THEN <<>>
            ELSE IF entry.mode = "staged_start" THEN entry.delta
            ELSE pref \o entry.delta
        trimmed ==
            IF Variant = "mutant_trim_visible" /\ Len(nextPref) > Threshold
            THEN SubSeq(nextPref, Len(nextPref) - Threshold + 1, Len(nextPref))
            ELSE nextPref
    IN [prefix |-> trimmed, open |-> entry.open]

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
    /\ stagedStarted = FALSE
    /\ skippedChunks = 0
    /\ Q = <<>>
    /\ committed = <<>>
    /\ stagedPrefix = <<>>
    /\ openTail = 0
    /\ history = 0
    /\ rejectedAttempts = {}
    /\ queuedLines = 0
    /\ queuedOpen = 0

ReceiveLine ==
    /\ gate = "staging"
    /\ openWords = 0
    /\ Len(rawLines) < MaxLines
    /\ LET nextLine == Line(attempt, Len(rawLines) + 1)
           raw2 == Append(rawLines, nextLine)
           stall == Variant = "mutant_throttle" /\ Len(raw2) > Threshold /\ skippedChunks = 0
           mode == IF stagedStarted \/ (Variant = "mutant_stale_retry" /\ attempt > 1)
                   THEN "staged_extend"
                   ELSE "staged_start"
       IN /\ rawLines' = raw2
          /\ IF stall
             THEN /\ skippedChunks' = 1
                  /\ UNCHANGED << stagedStarted, Q, queuedLines, queuedOpen >>
             ELSE /\ Q' = Append(Q, [mode |-> mode, delta |-> << nextLine >>, open |-> 0, fromOpen |-> FALSE])
                  /\ stagedStarted' = TRUE
                  /\ queuedLines' = Len(raw2)
                  /\ queuedOpen' = 0
                  /\ skippedChunks' = 0
    /\ UNCHANGED << attempt, gate, openWords, committed, stagedPrefix, openTail, history, rejectedAttempts >>

ReceiveOpenWord ==
    /\ gate = "staging"
    /\ openWords < 2
    /\ LET nextOpen == openWords + 1
           stall == Variant = "mutant_throttle" /\ Len(rawLines) >= Threshold /\ skippedChunks = 0
           mode == IF stagedStarted \/ (Variant = "mutant_stale_retry" /\ attempt > 1)
                   THEN "staged_extend"
                   ELSE "staged_start"
       IN /\ openWords' = nextOpen
          /\ IF stall
             THEN /\ skippedChunks' = 1
                  /\ UNCHANGED << stagedStarted, Q, queuedLines, queuedOpen >>
             ELSE /\ Q' = Append(Q, [mode |-> mode, delta |-> <<>>, open |-> nextOpen, fromOpen |-> TRUE])
                  /\ stagedStarted' = TRUE
                  /\ queuedLines' = Len(rawLines)
                  /\ queuedOpen' = nextOpen
                  /\ skippedChunks' = 0
    /\ UNCHANGED << attempt, gate, rawLines, committed, stagedPrefix, openTail, history, rejectedAttempts >>

Apply ==
    /\ Q /= <<>>
    /\ \E k \in 1..Len(Q) :
        LET applied ==
                IF Variant = "mutant_drop_skipped_delta"
                THEN ApplyEntry(stagedPrefix, Q[k])
                ELSE FoldEntries(stagedPrefix, SubSeq(Q, 1, k))
        IN /\ stagedPrefix' = applied.prefix
           /\ openTail' = applied.open
           /\ Q' = SubSeq(Q, k + 1, Len(Q))
    /\ UNCHANGED << attempt, gate, rawLines, openWords, stagedStarted, skippedChunks,
                    committed, history, rejectedAttempts, queuedLines, queuedOpen >>

GateAccept ==
    /\ gate = "staging"
    /\ Len(rawLines) > 0
    /\ gate' = "accepted"
    /\ stagedStarted' = FALSE
    /\ committed' = rawLines
    /\ stagedPrefix' = <<>>
    /\ openTail' = 0
    /\ Q' = Append(Q, [mode |-> "replace", delta |-> <<>>, open |-> 0, fromOpen |-> FALSE])
    /\ UNCHANGED << attempt, rawLines, openWords, skippedChunks, history, rejectedAttempts, queuedLines, queuedOpen >>

GateReject ==
    /\ gate = "staging"
    /\ Len(rawLines) > 0
    /\ gate' = "rejected"
    /\ rejectedAttempts' = rejectedAttempts \cup {attempt}
    /\ stagedStarted' = FALSE
    /\ rawLines' = <<>>
    /\ openWords' = 0
    /\ queuedLines' = 0
    /\ queuedOpen' = 0
    /\ skippedChunks' = 0
    /\ IF Variant = "mutant_reject_commits"
       THEN /\ committed' = rawLines
            /\ stagedPrefix' = <<>>
            /\ openTail' = 0
            /\ Q' = <<>>
       ELSE IF Variant = "mutant_stale_retry"
       THEN /\ UNCHANGED << committed, stagedPrefix, openTail, Q >>
       ELSE /\ stagedPrefix' = <<>>
            /\ openTail' = 0
            /\ Q' = <<>>
            /\ UNCHANGED << committed >>
    /\ UNCHANGED << attempt, history >>

Retry ==
    /\ gate = "rejected"
    /\ attempt < MaxAttempts
    /\ attempt' = attempt + 1
    /\ gate' = "staging"
    /\ rawLines' = <<>>
    /\ openWords' = 0
    /\ stagedStarted' = FALSE
    /\ skippedChunks' = 0
    /\ queuedLines' = 0
    /\ queuedOpen' = 0
    /\ UNCHANGED << Q, committed, stagedPrefix, openTail, history, rejectedAttempts >>

Cancel ==
    /\ gate = "staging"
    /\ (Len(stagedPrefix) > 0 \/ openTail > 0)
    /\ gate' = "cancelled"
    /\ committed' = stagedPrefix
    /\ stagedPrefix' = <<>>
    /\ openTail' = 0
    /\ Q' = <<>>
    /\ stagedStarted' = FALSE
    /\ skippedChunks' = 0
    /\ UNCHANGED << attempt, rawLines, openWords, history, rejectedAttempts, queuedLines, queuedOpen >>

ScrollToHistory ==
    /\ history < IF Variant = "mutant_staged_history"
                 THEN Len(committed) + Len(stagedPrefix)
                 ELSE Len(committed)
    /\ history' = history + 1
    /\ UNCHANGED << attempt, gate, rawLines, openWords, stagedStarted, skippedChunks,
                    Q, committed, stagedPrefix, openTail, rejectedAttempts, queuedLines, queuedOpen >>

Done ==
    /\ Q = <<>>
    /\ gate \in {"accepted", "cancelled"} \/ (gate = "rejected" /\ attempt = MaxAttempts)
    /\ UNCHANGED vars

Next ==
    ReceiveLine \/ ReceiveOpenWord \/ Apply \/ GateAccept \/ GateReject \/ Retry \/ Cancel \/ ScrollToHistory \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ attempt \in 1..MaxAttempts
    /\ gate \in {"staging", "accepted", "rejected", "cancelled"}
    /\ openWords \in 0..2
    /\ openTail \in 0..2
    /\ stagedStarted \in BOOLEAN
    /\ history \in Nat

StagedNeverInHistory ==
    gate = "staging" => history = 0

NoRejectedCommit ==
    \A i \in 1..Len(committed) : committed[i].a \notin rejectedAttempts

NoStalePrefixAcrossRetry ==
    (gate = "staging" /\ Q = <<>>) =>
        \A i \in 1..Len(stagedPrefix) : stagedPrefix[i].a = attempt

NoPrefixRecopyOnOpenWord ==
    \A i \in 1..Len(Q) : Q[i].fromOpen => Q[i].delta = <<>>

NoStallPastCap ==
    gate = "staging" => (queuedLines = Len(rawLines) /\ queuedOpen = openWords)

AllVisibleLinesKept ==
    (gate = "staging" /\ Q = <<>>) => (stagedPrefix = rawLines /\ openTail = openWords)

AcceptMatchesAuthoritative ==
    (gate = "accepted" /\ Q = <<>>) => (committed = rawLines /\ stagedPrefix = <<>> /\ openTail = 0)

CancelRetainsOnceNoStale ==
    gate = "cancelled" =>
        /\ stagedPrefix = <<>>
        /\ openTail = 0
        /\ Q = <<>>
        /\ \A i, j \in 1..Len(committed) : i /= j => committed[i] /= committed[j]

=============================================================================
