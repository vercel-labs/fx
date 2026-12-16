---------------------------- MODULE StreamTail ----------------------------
\* Abstract model of how fx shows a streamed markdown reply while it arrives.
\* Design record only; no product code. RULES.md R7.2 asks for this model.
\*
\* Tokens: "w" word, "o" open emphasis mark, "c" close emphasis mark, "nl" end
\* of line, "u" setext underline line (alone on its line, between two "nl").
\* Input domain (WellFormed): emphasis and setext headings only. Excluded: a line of only "o"/"c",
\* a "u" line with no word above it, and an "o" directly before a "c".
\* Why: CommonMark renders those as a thematic break, as text, or as an empty pair, which Batch does not model.
\*
\* Requirement NoUnfinalMark: never show a mark that is not final. A mark is identified by
\* its source token: every mark cell on screen is a mark of the final output on the same
\* row, with the same token.
\*
\* Requirement NoUnfinalCell: never show a cell in a kind it does not keep. Every word or
\* mark cell on screen is in the final output on the same row, from the same token, in the
\* same inline kind (plain, bold, or mark).
\*
\* Unpaced variants (original StreamTail model, 1 token per Receive, immediate reveal):
\*   "current"              today: held text is not shown, the tail is empty.
\*   "design_a"             held text is shown in the tail. A line whose nl has come shows
\*                          its final cells, as it will commit. The open line shows only its
\*                          decided prefix, in its final cells: fx shows whole words, so the
\*                          last word of the open line waits, and so does everything from an
\*                          "o" that has no "c" yet (FXC-2779). A blank comes before every
\*                          token except a "c" and a token right after an "o", as
\*                          tests/tla/drivers/assistant_stream/encode.ts writes them, so a
\*                          word is a run of tokens with no blank inside. A decided prefix
\*                          whose tokens are only "o" and "c" shows nothing (rule A).
\*   "current_repair"       fx before FXC-2779: the open line is repaired. An "o" opens bold
\*                          to the end of the held text, and a run of adjacent "c" with no
\*                          open "o" before it shows as marks once a token other than "c"
\*                          follows it on the line (rule B). A word shown bold under an "o"
\*                          that never closes turns plain, which NoUnfinalCell catches.
\*   "design_b"             no tail: each word is written at once, speculatively.
\*   "mutant_no_repair"     current_repair, but the open line shows an unclosed "o" as a mark cell.
\*   "mutant_tail_history"  design_a, but scrolling may move tail rows to history.
\*   "mutant_commit_early"  design_a, but a line commits at its nl, before a "u"
\*                          after it can be seen.
\*   "mutant_never_commit"  design_a, but committed never grows and the tail shows every row.
\*   "mutant_drop_waiting"  design_a, but the tail shows only the open line, not a line
\*                          that waits for a possible "u".
\*
\* Queued / live-frame variants (worker queues 1 presentation step per received chunk in Q;
\* UI reveals all of Q on the next writable frame, boundaries flush Q without waiting for a
\* timer, Finish commits only once Q is empty, and the language gate stages text in the tail
\* only until Accept or Reject):
\*   "design_next_frame"             next-frame visibility design: Reveal drains all of Q on
\*                                   the next writable frame, Boundary flushes pending text
\*                                   immediately before continuing, safe finish/cancel/gate,
\*                                   no blank handoff or duplicate history.
\*   "current_word_paced"            previous word-paced behavior: Reveal holds back part of Q
\*                                   for timed word steps across frames (breaks NextFrameShowsAll).
\*   "mutant_delayed_reveal"         planted artificial delay: Reveal takes fewer than Len(Q)
\*                                   steps when multiple steps are queued (breaks NextFrameShowsAll).
\*   "mutant_finish_ignores_tail"    Finish allowed while Q holds tail-only steps (breaks NoLossAtFinish).
\*   "mutant_boundary_skips_pending" Boundary runs while Q is non-empty without flushing Q first
\*                                   (breaks BoundaryShowsPending).
\*   "mutant_reject_commits"         GateReject commits staged text instead of clearing it
\*                                   (breaks NoRejectedCommit).
\*   "mutant_blank_handoff"          Reveal clears the screen to blank during a handoff
\*                                   (breaks RevealNeverShrinks).
\*   "mutant_duplicate_history"      Finish appends a duplicate committed row to history
\*                                   (breaks CommittedIsPrefixOfFinal).
\*
\* ScrollLag 0: the terminal scrolls as soon as rows overflow. 1: one row later.
\* ChunkMax: maximum tokens per received chunk. W: unused by design_next_frame; kept as a
\* constant (set to 1) for compatibility with shared configs.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS MaxLen, Variant, ScreenRows, ScrollLag, ChunkMax, W

VARIABLES
    fullSrc,           \* the whole token sequence, chosen at Init
    src,               \* the tokens received so far
    committed,         \* finished rows, append only
    tail,              \* rows below committed
    history,           \* rows moved into terminal scrollback
    spec,              \* design_b only: a word after an open mark is written as bold
    Q,                 \* FIFO queue of presentation steps awaiting the next writable frame
    shown,             \* revealed screen record: [rows |-> ..., len |-> ...]
    stalled,           \* Reveal actions since the oldest queued step arrived
    gate,              \* language gate state: "none", "staging", "accepted", "rejected"
    finished,          \* flag: TRUE once Finish has committed the reply
    cancelled,         \* flag: TRUE once Cancel has stopped the turn
    stagedIds,         \* token indices received while gate = "staging"
    lastRevealCount,   \* steps shown by the immediately preceding Reveal
    lastRevealQueue,   \* Len(Q) before that Reveal
    lastBoundaryQueue, \* Len(Q) left unshown when Boundary ran (must be 0)
    lastBoundaryLen    \* Len(src) at the last Boundary, to avoid redundant boundary stutters

vars == << fullSrc, src, committed, tail, history, spec, Q, shown, stalled, gate,
           finished, cancelled, stagedIds, lastRevealCount, lastRevealQueue,
           lastBoundaryQueue, lastBoundaryLen >>

Toks == {"w", "o", "c", "nl", "u"}

QueuedVariants == {
    "design_next_frame",
    "current_word_paced",
    "mutant_delayed_reveal",
    "mutant_finish_ignores_tail",
    "mutant_boundary_skips_pending",
    "mutant_reject_commits",
    "mutant_blank_handoff",
    "mutant_duplicate_history"
}
IsQueued(V) == V \in QueuedVariants

Min(a, b) == IF a <= b THEN a ELSE b
Max(a, b) == IF a >= b THEN a ELSE b

\* A line of only "o" and "c" tokens, from a line start to the next nl or the end.
MarkOnlyLine(s) ==
    \E i \in 1..Len(s) :
        /\ s[i] \in {"o", "c"}
        /\ (i = 1 \/ s[i - 1] = "nl")
        /\ \A j \in i..Len(s) : (\A k \in i..j : s[k] /= "nl") => s[j] \in {"o", "c"}

\* A "u" sits alone on its line, directly after an "nl" and directly before one, and the
\* line above it has a word. No "o" is directly followed by "c". No line is only marks.
WellFormed(s) ==
    /\ \A i \in 1..Len(s) :
        s[i] = "u" => (i > 1 /\ s[i - 1] = "nl" /\ i < Len(s) /\ s[i + 1] = "nl")
    /\ \A i \in 1..Len(s) :
        s[i] = "u" => (\E k \in 1..(i - 2) : s[k] = "w" /\ (\A m \in k..(i - 2) : s[m] /= "nl"))
    /\ \A i \in 1..(Len(s) - 1) : ~(s[i] = "o" /\ s[i + 1] = "c")
    /\ ~MarkOnlyLine(s)

Sources == { s \in UNION { [1..n -> Toks] : n \in 1..MaxLen } : WellFormed(s) }

\* Every token keeps its position in fullSrc: the word index n.
Tokens(s) == [i \in 1..Len(s) |-> [n |-> i, tok |-> s[i]]]

\* Split a token sequence into lines. The last line is the open one; an "nl"
\* ends a line and is not part of any line.
RECURSIVE LinesOf(_)
LinesOf(ts) ==
    IF ts = <<>> THEN <<<<>>>>
    ELSE LET rest == LinesOf(Tail(ts))
         IN IF Head(ts).tok = "nl"
            THEN <<<<>>>> \o rest
            ELSE <<<<Head(ts)>> \o rest[1]>> \o Tail(rest)

Lines(s) == LinesOf(Tokens(s))

IsUOnly(line) == Len(line) = 1 /\ line[1].tok = "u"

\* Rule A: a line of tokens that are all "o" or "c" (and at least one).
MarksOnly(line) == Len(line) > 0 /\ \A j \in 1..Len(line) : line[j].tok \in {"o", "c"}

\* Line i is a setext heading when the line after it is a "u" line that has ended (its
\* nl has come). Until then fx shows the line as text, and so does the tail.
HeadingAt(i, L) == i + 1 < Len(L) /\ IsUOnly(L[i + 1])

HasClose(ts) == \E j \in 1..Len(ts) : ts[j].tok = "c"


WordKind(heading, bold) == IF heading THEN "heading" ELSE IF bold THEN "bold" ELSE "plain"

\* Cells of one line, by mode:
\*   "final"   the reference rule: a paired mark is hidden, an unpaired "o" or a
\*             lone "c" is a "mark" cell.
\*   "tail"    current_repair's rule: an "o" opens bold to the end of the held text, and
\*             a run of "c" with no open "o" before it is a "mark" cell only when a
\*             token other than "c" follows it on the line (rule B).
\*   "mutant"  the final rule for "o", but the repaired rule for "c".
RECURSIVE Cells(_, _, _, _)
Cells(ts, bold, heading, mode) ==
    IF ts = <<>> THEN <<>>
    ELSE LET x == Head(ts)
             rest == Tail(ts)
         IN IF x.tok = "w"
            THEN << [k |-> WordKind(heading, bold), n |-> x.n] >> \o Cells(rest, bold, heading, mode)
            ELSE IF x.tok = "o" /\ mode = "tail"
            THEN Cells(rest, TRUE, heading, mode)
            ELSE IF x.tok = "o" /\ (bold \/ ~HasClose(rest))
            THEN << [k |-> "mark", n |-> x.n] >> \o Cells(rest, bold, heading, mode)
            ELSE IF x.tok = "o"
            THEN Cells(rest, TRUE, heading, mode)
            ELSE IF x.tok = "c" /\ mode /= "final" /\ ~bold /\ \E k \in 1..Len(rest) : rest[k].tok /= "c"
            THEN << [k |-> "mark", n |-> x.n] >> \o Cells(rest, FALSE, heading, mode)
            ELSE IF x.tok = "c" /\ (mode /= "final" \/ bold)
            THEN Cells(rest, FALSE, heading, mode)
            ELSE IF x.tok = "c"
            THEN << [k |-> "mark", n |-> x.n] >> \o Cells(rest, bold, heading, mode)
            ELSE Cells(rest, bold, heading, mode)

\* A blank comes before token j unless it is a "c" or the token before it is an "o"
\* (tests/tla/drivers/assistant_stream/encode.ts pieceOf), so a word starts at j.
WordStart(ts, j) == j = 1 \/ (ts[j - 1].tok /= "o" /\ ts[j].tok /= "c")

\* Start of the word that holds token k.
WordOf(ts, k) == CHOOSE g \in 1..k : WordStart(ts, g) /\ \A h \in (g + 1)..k : ~WordStart(ts, h)

\* An "o" at k that the final rule shows as a mark: it has no partner in ts yet.
UnpairedOpener(ts, k) ==
    /\ ts[k].tok = "o"
    /\ \E j \in 1..Len(Cells(ts, FALSE, FALSE, "final")) :
           Cells(ts, FALSE, FALSE, "final")[j] = [k |-> "mark", n |-> ts[k].n]

\* Drops everything from the word of the first unpaired "o", until none is left: a pair
\* that the cut split loses its "c" and must wait too.
RECURSIVE Settle(_)
Settle(ts) ==
    LET open == { k \in 1..Len(ts) : UnpairedOpener(ts, k) }
    IN IF open = {} THEN ts
       ELSE LET first == CHOOSE k \in open : \A m \in open : k <= m
            IN Settle(SubSeq(ts, 1, WordOf(ts, first) - 1))

\* The decided prefix of an open line: its last word may still grow, so it waits, and
\* so does everything from an "o" that has no "c" yet (src/core/agent/presentation/
\* inline_render.zig decidedOpenLength).
Decided(ts) == IF ts = <<>> THEN ts ELSE Settle(SubSeq(ts, 1, WordOf(ts, Len(ts)) - 1))

\* Position in ts of the token that a cell shows.
PosOf(ts, n) == CHOOSE p \in 1..Len(ts) : ts[p].n = n

\* The wrap's hold on the open line (src/ui/render_engine/assistant_wrap.zig
\* OpenLineWords): each of the line's last two words waits when another word comes
\* before it on its row, since a later word could still move it to another row. A
\* word is a group of tokens between blanks that shows a cell. The driver's rows are
\* wide, so the open line is one row. cs are the cells of ts.
WrapShown(ts, cs) ==
    LET starts == { WordOf(ts, PosOf(ts, cs[j].n)) : j \in 1..Len(cs) }
        k == Cardinality(starts)
        Nth(r) == CHOOSE g \in starts : Cardinality({ h \in starts : h < g }) = r - 1
        cut == IF k >= 3 THEN Nth(k - 1) ELSE IF k = 2 THEN Nth(2) ELSE Len(ts) + 1
    IN SelectSeq(cs, LAMBDA c : PosOf(ts, c.n) < cut)

\* The cells of open line ts: its decided prefix in final cells, less what the wrap holds.
OpenCells(ts, heading) ==
    IF MarksOnly(Decided(ts)) THEN <<>>
    ELSE WrapShown(Decided(ts), Cells(Decided(ts), FALSE, heading, "final"))

\* Line i is final when the line after it has ended (its nl has come), or the stream
\* ended. fx holds a line until the next line is processed, and it processes a line
\* only once its nl has come. A blank line that has ended also settles the line before
\* it, so it needs no case of its own. A heading line is final when its "u" line ended.
\* mutant_commit_early drops the wait: a line commits at its own nl.
Final(i, L, e, V) ==
    IF V = "mutant_commit_early"
    THEN (i < Len(L) \/ e)
    ELSE (e \/ (i + 1 < Len(L)))

\* Per line: whether it is final, whether its nl has come (it is not the open line),
\* whether it renders nothing (a "u" line, or the empty open line after a final nl),
\* and its cells in each mode.
Info(s, e, V) ==
    LET L == Lines(s)
        m == Len(L)
    IN [i \in 1..m |->
            [final  |-> Final(i, L, e, V),
             ended  |-> i < m,
             skip   |-> IsUOnly(L[i]) \/ (i = m /\ Len(L[i]) = 0),
             fcells |-> Cells(L[i], FALSE, HeadingAt(i, L), "final"),
             tcells |-> OpenCells(L[i], HeadingAt(i, L)),
             rcells |-> IF i = m /\ MarksOnly(L[i]) THEN <<>> ELSE Cells(L[i], FALSE, HeadingAt(i, L), "tail"),
             mcells |-> Cells(L[i], FALSE, HeadingAt(i, L), "mutant")]]

RECURSIVE CollectFinal(_), CollectHeld(_, _)
CollectFinal(inf) ==
    IF inf = <<>> THEN <<>>
    ELSE (IF inf[1].final /\ ~inf[1].skip THEN << inf[1].fcells >> ELSE <<>>)
         \o CollectFinal(Tail(inf))

\* A held line whose nl has come shows its final cells. Only the open line shows its
\* decided cells, or, in current_repair, repaired cells, or, in mutant_no_repair, its
\* unclosed marks.
CollectHeld(inf, V) ==
    IF inf = <<>> THEN <<>>
    ELSE (IF ~inf[1].final /\ ~inf[1].skip
          THEN << IF inf[1].ended THEN inf[1].fcells
                  ELSE IF V = "mutant_no_repair" THEN inf[1].mcells
                  ELSE IF V = "current_repair" THEN inf[1].rcells
                  ELSE inf[1].tcells >>
          ELSE <<>>)
         \o CollectHeld(Tail(inf), V)

\* Rows that are final, in order: what committed should hold.
Rendered(s, e, V) == CollectFinal(Info(s, e, V))

\* mutant_never_commit and staging tail: every row is shown in the tail, final or not,
\* except an underline line or the empty open line.
RECURSIVE CollectAllTail(_)
CollectAllTail(inf) ==
    IF inf = <<>> THEN <<>>
    ELSE (IF inf[1].skip THEN <<>> ELSE << IF inf[1].ended THEN inf[1].fcells ELSE inf[1].tcells >>)
         \o CollectAllTail(Tail(inf))

\* mutant_drop_waiting: only the open line (the last one) can be shown in the tail.
OpenOnly(inf) ==
    IF inf = <<>> THEN <<>>
    ELSE LET last == inf[Len(inf)]
         IN IF last.final \/ last.skip THEN <<>> ELSE << last.tcells >>

\* Rows that are not final yet: what the tail shows.
Held(s, e, V) ==
    IF V = "current" \/ V = "design_b" THEN <<>>
    ELSE IF V = "mutant_never_commit" THEN CollectAllTail(Info(s, e, V))
    ELSE IF V = "mutant_drop_waiting" THEN OpenOnly(Info(s, e, V))
    ELSE CollectHeld(Info(s, e, V), V)

\* Reference rendering of a finished sequence.
Batch(s) == Rendered(s, TRUE, "design_a")

\* Presentation of prefix s under end-flag e and gate state g.
Presentation(s, e, g, V) ==
    IF s = <<>> THEN <<>>
    ELSE IF g = "staging" THEN CollectAllTail(Info(s, FALSE, V))
    ELSE Rendered(s, e, V) \o Held(s, e, V)

\* Worker presentation step for token prefix s.
StepFor(s, g, V) ==
    [committed |-> IF g = "staging" THEN <<>> ELSE Rendered(s, FALSE, V),
     tail      |-> IF g = "staging" THEN CollectAllTail(Info(s, FALSE, V)) ELSE Held(s, FALSE, V),
     len       |-> Len(s),
     age       |-> 0]

Screen == IF IsQueued(Variant) THEN shown.rows ELSE committed \o tail

\* Word indexes on screen. A word is any cell that is not a "mark".
ScreenWords(scr) ==
    UNION { { scr[l][j].n : j \in { jj \in 1..Len(scr[l]) : scr[l][jj].k /= "mark" } }
            : l \in 1..Len(scr) }

IsPrefix(a, b) == Len(a) <= Len(b) /\ \A j \in 1..Len(a) : a[j] = b[j]

\* design_b: the token is written at once. A line break is written when the
\* next token arrives, so a trailing nl adds no empty row. The rest is guessed.
DBStep(c, src0, tok, sp) ==
    LET atLineStart == (src0 = <<>> \/ src0[Len(src0)] = "nl")
        base == IF atLineStart THEN Append(c, <<>>) ELSE c
        last == Len(base)
        n == Len(src0) + 1
    IN IF tok = "w"
       THEN [c |-> [base EXCEPT ![last] = Append(base[last], [k |-> IF sp THEN "bold" ELSE "plain", n |-> n])], sp |-> sp]
       ELSE IF tok = "o"
       THEN [c |-> base, sp |-> TRUE]
       ELSE IF tok = "c" /\ sp
       THEN [c |-> base, sp |-> FALSE]
       ELSE IF tok = "c"
       THEN [c |-> [base EXCEPT ![last] = Append(base[last], [k |-> "mark", n |-> n])], sp |-> FALSE]
       ELSE IF tok = "nl"
       THEN [c |-> base, sp |-> FALSE]
       ELSE [c |-> base, sp |-> sp]

Init ==
    /\ fullSrc \in Sources
    /\ src = <<>>
    /\ committed = <<>>
    /\ tail = <<>>
    /\ history = 0
    /\ spec = FALSE
    /\ Q = <<>>
    /\ shown = [rows |-> <<>>, len |-> 0]
    /\ stalled = 0
    /\ gate \in (IF ~IsQueued(Variant) THEN {"none"}
                 ELSE IF Variant = "mutant_reject_commits" THEN {"staging"}
                 ELSE {"none", "staging"})
    /\ finished = FALSE
    /\ cancelled = FALSE
    /\ stagedIds = {}
    /\ lastRevealCount = 0
    /\ lastRevealQueue = 0
    /\ lastBoundaryQueue = 0
    /\ lastBoundaryLen = 0

\* Unpaced Receive (original StreamTail variants).
ReceiveUnpaced ==
    /\ Len(src) < Len(fullSrc)
    /\ LET tok == fullSrc[Len(src) + 1]
           s2 == Append(src, tok)
           e2 == Len(s2) = Len(fullSrc)
           step == DBStep(committed, src, tok, spec)
           rows == Rendered(s2, e2, Variant)
           comm2 == IF Variant = "design_b"
                    THEN step.c
                    ELSE IF Variant = "mutant_never_commit"
                    THEN committed
                    ELSE committed \o SubSeq(rows, Len(committed) + 1, Len(rows))
           tail2 == Held(s2, e2, Variant)
       IN /\ src' = s2
          /\ committed' = comm2
          /\ tail' = tail2
          /\ shown' = [rows |-> comm2 \o tail2, len |-> Len(s2)]
          /\ spec' = IF Variant = "design_b" THEN step.sp ELSE FALSE
    /\ UNCHANGED << fullSrc, history, Q, stalled, gate, finished, cancelled, stagedIds,
                  lastRevealCount, lastRevealQueue, lastBoundaryQueue, lastBoundaryLen >>

\* Queued Receive: one chunk of 1..ChunkMax tokens arrives; worker queues one step for the
\* chunk (or one per token in current_word_paced / mutant_delayed_reveal so artificial
\* pacing can split a single chunk across frames).
ReceiveQueued ==
    /\ ~finished /\ ~cancelled /\ gate /= "rejected"
    /\ Len(src) < Len(fullSrc)
    /\ \E c \in 1..Min(ChunkMax, Len(fullSrc) - Len(src)) :
        LET s2 == SubSeq(fullSrc, 1, Len(src) + c)
        IN /\ src' = s2
           /\ stagedIds' = IF gate = "staging"
                           THEN stagedIds \cup ((Len(src) + 1)..Len(s2))
                           ELSE stagedIds
           /\ Q' = IF Variant \in {"current_word_paced", "mutant_delayed_reveal"}
                   THEN Q \o [j \in 1..c |-> StepFor(SubSeq(fullSrc, 1, Len(src) + j), gate, Variant)]
                   ELSE Append(Q, StepFor(s2, gate, Variant))
           /\ lastRevealCount' = 0
           /\ lastRevealQueue' = 0
           /\ lastBoundaryQueue' = 0
    /\ UNCHANGED << fullSrc, committed, tail, history, spec, shown, stalled, gate,
                  finished, cancelled, lastBoundaryLen >>

Receive == IF IsQueued(Variant) THEN ReceiveQueued ELSE ReceiveUnpaced

\* Next writable frame: reveals all queued steps at once, showing the latest combined state.
\* current_word_paced and mutant_delayed_reveal hold back part of Q across frames, breaking
\* NextFrameShowsAll. mutant_blank_handoff clears the screen to blank during a handoff,
\* breaking RevealNeverShrinks.
Reveal ==
    /\ IsQueued(Variant)
    /\ ~finished /\ ~cancelled /\ gate /= "rejected"
    /\ Q /= <<>>
    /\ LET kChoices == IF Variant \in {"current_word_paced", "mutant_delayed_reveal"}
                       THEN 1..Len(Q)
                       ELSE {Len(Q)}
       IN \E k \in kChoices :
            LET chosen == Q[k]
                rem == [i \in 1..(Len(Q) - k) |-> [Q[k + i] EXCEPT !.age = @ + 1]]
                blank == Variant = "mutant_blank_handoff" /\ shown.rows /= <<>>
            IN /\ committed' = IF blank THEN <<>> ELSE chosen.committed
               /\ tail' = IF blank THEN <<>> ELSE chosen.tail
               /\ shown' = IF blank
                           THEN [rows |-> <<>>, len |-> 0]
                           ELSE [rows |-> chosen.committed \o chosen.tail, len |-> chosen.len]
               /\ Q' = rem
               /\ stalled' = IF rem = <<>> THEN 0 ELSE rem[1].age
               /\ lastRevealCount' = k
               /\ lastRevealQueue' = Len(Q)
               /\ lastBoundaryQueue' = 0
    /\ UNCHANGED << fullSrc, src, history, spec, gate, finished, cancelled, stagedIds, lastBoundaryLen >>

\* Block or tool boundary: flushes all pending text immediately with no timer wait.
\* mutant_boundary_skips_pending leaves Q unshown at the boundary, breaking BoundaryShowsPending.
Boundary ==
    /\ IsQueued(Variant)
    /\ ~finished /\ ~cancelled
    /\ gate \in {"none", "accepted"}
    /\ Len(src) > 0
    /\ lastBoundaryLen < Len(src)
    /\ IF Variant = "mutant_boundary_skips_pending" /\ Q /= <<>>
       THEN /\ lastRevealCount' = 0
            /\ lastRevealQueue' = 0
            /\ lastBoundaryQueue' = Len(Q)
            /\ lastBoundaryLen' = Len(src)
            /\ UNCHANGED << committed, tail, shown, Q, stalled >>
       ELSE IF Q /= <<>>
       THEN LET last == Q[Len(Q)]
            IN /\ committed' = last.committed
               /\ tail' = last.tail
               /\ shown' = [rows |-> last.committed \o last.tail, len |-> last.len]
               /\ Q' = <<>>
               /\ stalled' = 0
               /\ lastRevealCount' = Len(Q)
               /\ lastRevealQueue' = Len(Q)
               /\ lastBoundaryQueue' = 0
               /\ lastBoundaryLen' = Len(src)
       ELSE /\ lastRevealCount' = 0
            /\ lastRevealQueue' = 0
            /\ lastBoundaryQueue' = 0
            /\ lastBoundaryLen' = Len(src)
            /\ UNCHANGED << committed, tail, shown, Q, stalled >>
    /\ UNCHANGED << fullSrc, src, history, spec, gate, finished, cancelled, stagedIds >>

\* Turn Finish / commit: must wait until Q is empty and gate is not staging/rejected.
Finish ==
    /\ IsQueued(Variant)
    /\ ~finished /\ ~cancelled
    /\ gate \in {"none", "accepted"}
    /\ Len(src) = Len(fullSrc)
    /\ IF Variant = "mutant_finish_ignores_tail"
       THEN (Q = <<>> \/ \A i \in 1..Len(Q) : Q[i].committed = committed)
       ELSE Q = <<>>
    /\ LET base == IF Variant = "mutant_finish_ignores_tail" /\ Q /= <<>>
                   THEN IF shown.len = 0 THEN <<>>
                        ELSE Rendered(SubSeq(src, 1, shown.len), TRUE, Variant)
                   ELSE Rendered(src, TRUE, Variant)
           comm2 == IF Variant = "mutant_duplicate_history" /\ Len(base) > 0
                    THEN Append(base, base[Len(base)])
                    ELSE base
           len2 == IF Variant = "mutant_finish_ignores_tail" /\ Q /= <<>>
                   THEN shown.len
                   ELSE Len(src)
       IN /\ committed' = comm2
          /\ tail' = <<>>
          /\ shown' = [rows |-> comm2, len |-> len2]
    /\ finished' = TRUE
    /\ lastRevealCount' = 0
    /\ lastRevealQueue' = 0
    /\ lastBoundaryQueue' = 0
    /\ UNCHANGED << fullSrc, src, history, spec, Q, stalled, gate, cancelled, stagedIds, lastBoundaryLen >>

\* Language gate accepts the staged candidate text.
GateAccept ==
    /\ IsQueued(Variant)
    /\ ~finished /\ ~cancelled
    /\ gate = "staging"
    /\ Len(src) > 0
    /\ gate' = "accepted"
    /\ LET comm2 == IF shown.len = 0 THEN <<>> ELSE Rendered(SubSeq(src, 1, shown.len), FALSE, Variant)
           tail2 == IF shown.len = 0 THEN <<>> ELSE Held(SubSeq(src, 1, shown.len), FALSE, Variant)
       IN /\ committed' = comm2
          /\ tail' = tail2
          /\ shown' = [rows |-> comm2 \o tail2, len |-> shown.len]
          /\ Q' = [i \in 1..Len(Q) |->
                   [StepFor(SubSeq(src, 1, Q[i].len), "accepted", Variant) EXCEPT !.age = Q[i].age]]
          /\ lastRevealCount' = 0
          /\ lastRevealQueue' = 0
          /\ lastBoundaryQueue' = 0
    /\ UNCHANGED << fullSrc, src, history, spec, stalled, finished, cancelled, stagedIds, lastBoundaryLen >>

\* Language gate rejects the staged candidate text: clears tail and commits nothing.
GateReject ==
    /\ IsQueued(Variant)
    /\ ~finished /\ ~cancelled
    /\ gate = "staging"
    /\ Len(src) > 0
    /\ gate' = "rejected"
    /\ IF Variant = "mutant_reject_commits"
       THEN LET comm2 == Rendered(src, TRUE, Variant)
            IN /\ committed' = comm2
               /\ tail' = <<>>
               /\ shown' = [rows |-> comm2, len |-> Len(src)]
       ELSE /\ committed' = <<>>
            /\ tail' = <<>>
            /\ shown' = [rows |-> <<>>, len |-> 0]
    /\ Q' = <<>>
    /\ stalled' = 0
    /\ lastRevealCount' = 0
    /\ lastRevealQueue' = 0
    /\ lastBoundaryQueue' = 0
    /\ UNCHANGED << fullSrc, src, history, spec, finished, cancelled, stagedIds, lastBoundaryLen >>

\* Cancel stops the turn fast at any active step.
Cancel ==
    /\ IsQueued(Variant)
    /\ ~finished /\ ~cancelled /\ gate /= "rejected"
    /\ cancelled' = TRUE
    /\ Q' = <<>>
    /\ stalled' = 0
    /\ IF gate = "staging"
       THEN /\ committed' = <<>>
            /\ tail' = <<>>
            /\ shown' = [rows |-> <<>>, len |-> 0]
       ELSE UNCHANGED << committed, tail, shown >>
    /\ lastRevealCount' = 0
    /\ lastRevealQueue' = 0
    /\ lastBoundaryQueue' = 0
    /\ UNCHANGED << fullSrc, src, history, spec, gate, finished, stagedIds, lastBoundaryLen >>

\* The terminal moves a row into scrollback. Only committed rows may go there.
ScrollToHistory ==
    /\ Len(Screen) > ScreenRows + ScrollLag
    /\ history < (IF Variant = "mutant_tail_history" THEN Len(Screen) ELSE Len(committed))
    /\ history' = history + 1
    /\ UNCHANGED << fullSrc, src, committed, tail, spec, Q, shown, stalled, gate,
                  finished, cancelled, stagedIds, lastRevealCount, lastRevealQueue,
                  lastBoundaryQueue, lastBoundaryLen >>

Done ==
    /\ IF IsQueued(Variant)
       THEN (finished \/ cancelled \/ gate = "rejected")
       ELSE Len(src) = Len(fullSrc)
    /\ UNCHANGED vars

Next ==
    IF IsQueued(Variant)
    THEN Receive \/ Reveal \/ Boundary \/ Finish \/ GateAccept \/ GateReject \/ Cancel \/ ScrollToHistory \/ Done
    ELSE Receive \/ ScrollToHistory \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ \A i \in 1..Len(src) : src[i] \in Toks
    /\ history \in Nat
    /\ spec \in BOOLEAN
    /\ stalled \in Nat
    /\ gate \in {"none", "staging", "accepted", "rejected"}
    /\ finished \in BOOLEAN
    /\ cancelled \in BOOLEAN
    /\ shown.len \in 0..Len(src)
    /\ Len(Q) <= MaxLen
    /\ \A i \in 1..Len(Q) : Q[i].len \in 1..Len(src) /\ Q[i].age \in Nat
    /\ lastRevealCount \in Nat
    /\ lastRevealQueue \in Nat
    /\ lastBoundaryQueue \in Nat
    /\ lastBoundaryLen \in 0..Len(src)

\* 1. Committed rows are never different from the rows the final output has, and never repeat.
CommittedIsPrefixOfFinal ==
    LET finalRows == Batch(fullSrc)
    IN /\ Len(committed) <= Len(finalRows)
       /\ \A i \in 1..Len(committed) : IsPrefix(committed[i], finalRows[i])

\* 2. Once the whole sequence is in and nothing is held, committed is the final output.
FinalEqualsBatch ==
    (Len(src) = Len(fullSrc) /\ tail = <<>>) => committed = Batch(fullSrc)

\* 2b. At the end of the stream nothing is held, and committed is the final output.
\* Unlike FinalEqualsBatch, it still checks the output when the tail is not empty.
EndCommitsAll == Len(src) = Len(fullSrc) => (tail = <<>> /\ committed = Batch(fullSrc))

\* 3. Only committed rows can be in scrollback.
HistoryOnlyCommitted == history <= Len(committed)

\* 4. Never show a mark that is not final. A mark is identified by its source token (n),
\* not by its cell index: a final mark may stay hidden, so the index can differ.
NoUnfinalMark ==
    LET B == Batch(fullSrc)
    IN \A l \in 1..Len(Screen) : \A j \in 1..Len(Screen[l]) :
           Screen[l][j].k = "mark" => (l <= Len(B) /\ \E jj \in 1..Len(B[l]) : B[l][jj] = Screen[l][j])

\* 5. Every word is on screen in the step it arrives. A word is never on a "u"
\* line, so the clause "not inside a u line" holds for every word.
EveryWordVisible ==
    \A i \in 1..Len(src) : src[i] = "w" => i \in ScreenWords(Screen)

\* 5b. Every decided word is on screen in the step it arrives. A word of the open line
\* waits only while it is the line's last word, comes after an "o" that has no "c"
\* yet, or is one of the two words the wrap holds; when the stream ends nothing waits.
WaitingWords ==
    IF Len(src) = Len(fullSrc) THEN {}
    ELSE LET L == Lines(src)
             open == L[Len(L)]
             shownCells == OpenCells(open, HeadingAt(Len(L), L))
         IN { open[j].n : j \in { jj \in 1..Len(open) : open[jj].tok = "w" } }
            \ { shownCells[j].n : j \in 1..Len(shownCells) }

EveryDecidedWordVisible ==
    \A i \in 1..Len(src) : (src[i] = "w" /\ i \notin WaitingWords) => i \in ScreenWords(Screen)

\* 5c. Never show a cell in a kind it does not keep. A setext line that waits for its "u"
\* shows as text and then turns into a heading; that is a line kind, which this property
\* leaves to the held-line rule, so it skips a row that ends as a heading.
HeadingRow(row) == \E j \in 1..Len(row) : row[j].k = "heading"

NoUnfinalCell ==
    LET B == Batch(fullSrc)
    IN \A l \in 1..Len(Screen) : \A j \in 1..Len(Screen[l]) :
           /\ l <= Len(B)
           /\ (HeadingRow(B[l]) \/ \E jj \in 1..Len(B[l]) : B[l][jj] = Screen[l][j])

\* A word that is on screen stays on screen.
VisibleNeverShrinks ==
    [][ ScreenWords(committed \o tail) \subseteq ScreenWords(committed' \o tail') ]_vars

\* A word on screen stays on screen while the language gate keeps its state: a reject or a
\* cancel may clear a staged preview, nothing else may take a shown word away or flash blank.
RevealNeverShrinks ==
    [][ (gate' = gate /\ cancelled' = cancelled) =>
            ScreenWords(committed \o tail) \subseteq ScreenWords(committed' \o tail') ]_vars

\* 6. The revealed screen is always the presentation of a prefix of the received tokens, in order.
ShownIsPrefix ==
    /\ shown.len \in 0..Len(src)
    /\ shown.rows = Presentation(SubSeq(src, 1, shown.len), finished, gate, Variant)

\* 7. Every Reveal shows all queued steps on the next writable frame with no artificial delay.
NextFrameShowsAll ==
    lastRevealCount > 0 => (lastRevealCount = lastRevealQueue /\ Q = <<>> /\ stalled = 0)

\* 8. When Finish happens, Q is empty and the screen shows every received token.
NoLossAtFinish ==
    finished => (Q = <<>> /\ shown.len = Len(src) /\ committed = Batch(src) /\ tail = <<>>)

\* 9. A boundary flushes all pending text before continuing (no boundary delay and no unshown queue).
BoundaryShowsPending ==
    /\ lastBoundaryQueue = 0
    /\ (lastBoundaryLen > 0 /\ ~cancelled /\ gate /= "rejected") => shown.len >= lastBoundaryLen

\* 10. No token received while staging ever reaches committed rows after GateReject.
NoRejectedCommit ==
    (gate = "rejected") =>
        \A l \in 1..Len(committed) : \A j \in 1..Len(committed[l]) :
            committed[l][j].n \notin stagedIds

=============================================================================
