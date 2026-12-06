----------------------------- MODULE FlowLedger -----------------------------
\* A resumed history (startup, the session picker, a session switch, the
\* relaunch after an update) fills the terminal's scrollback a slice a frame
\* while a live turn shows and changes below it. One record, the ledger, owns
\* the boundary between the history written to scrollback and the live view.
\*
\* In the code (`src/ui/transcript/runtime.zig`), the ledger is the stable
\* commit anchor: `history_visual_offset` is what the terminal holds, the
\* rows from it to `visual_offset` are owed (`history_catchup_pending`), and
\* `installed_flow_unwritten` marks a flow none of whose rows is written yet.
\* A slice is `history_bytes_per_frame` of the flow (`historySliceRows`).
\* The code meets L7 only for frames without a content change: a content
\* change still prepares the whole store again (FXC-1862).
\*
\* Rows are whole terminal rows; columns, colors and wrapping are left to the
\* transcript window model. `screen` is S rows. A row reaches native
\* scrollback (`sb`) only by scrolling off the top: fx sets no scroll region.
\* Rows above fx's first owned row are the shell's (`pres`); they scroll out
\* first.
\*
\* The flow: history rows <<"h", gen, i>> (immutable), then live rows
\* <<"l", gen, j, version>>. A live row is final once j <= liveFinal; only
\* final rows may reach scrollback, because a row there can never change. The
\* code writes a row behind the live view only when the finality floor allows
\* it and the row's bytes are what the last frame committed
\* (`compatibleCommittedHistoryReplayRange`); a row still changing, such as a
\* growing tool group's count, waits. A
\* prompt sent but not yet in the store shows as its card, <<"c", gen>>, at
\* the bottom of the live view; it never reaches scrollback.
\*
\* A resize keeps main's one-frame replay of the whole flow. That is a
\* ruling, not a result of this model, so the frame bounds (L4, L7) do not
\* apply to it.
\*
\* Variant:
\*   "design"   each frame prepares only the history rows of its slice and the
\*              live rows, writes the next slice from fx's first owned row,
\*              so the rows that scroll out are the oldest unpublished ones,
\*              then repaints the live view. It counts as published only the
\*              rows that scrolled out. A frame is due whenever rows are owed.
\*   "current"  the catch-up before this design: it publishes the same way,
\*              but the screen then shows the history at the catch-up point,
\*              not the live view.
\*   "main"     the older resume: the whole gap in one frame.
\*   "mutant_count_written"       counts every written row as published.
\*   "mutant_start_below_top"     starts the slice one row below fx's first row.
\*   "mutant_publish_mutable"     publishes live rows that are not final.
\*   "mutant_alt_write"           writes slices while Ctrl+O owns the alt screen.
\*   "mutant_partial_counts_plan" counts a partly written frame as planned.
\*   "mutant_partial_drops_debt"  the recovery after a partly written frame
\*                                forgets the rows still owed and counts
\*                                them as written.
\*   "mutant_partial_moves_view"  the rows a partly written frame wrote move
\*                                the live view's top too, past the flow.
\*   "mutant_partial_scrolls_screen" the recovery after a partly written frame
\*                                scrolls the rows on screen out for the rows
\*                                the frame still owed, which are on no screen.
\*   "mutant_spin"                frames whenever any debt is left, even one no
\*                                frame can move (busy loop).
\*   "mutant_recover_holds"       a recovery frame after a live row landed
\*                                paints the live view but keeps the receipt
\*                                it started from, so it stays recovering and
\*                                frames again with nothing changed (busy loop).
\*   "mutant_recut_drops_behind"  a cut recovery frame after the last slice
\*                                forgets that the frame it recovers from
\*                                wrote rows behind the live view; rows the
\*                                view passes then commit with no debt, and
\*                                no frame writes them.
\*   "mutant_reset_resends"       a resize's replay a busy terminal cut is
\*                                sent again from the start, and cut again,
\*                                without end (busy loop).
\*   "mutant_drop_debt"           a live row's replacement drops the debt.
\*   "mutant_stale_prepare"       a frame paints the live rows prepared by the
\*                                frame before it, as a second frame source
\*                                does when the store adopts a prompt (the
\*                                handoff gap).
\*   "mutant_pacing_flag"         pacing is a flag beside the ledger, and a
\*                                live row's replacement (a rebase) clears it;
\*                                an unpaced frame cannot move the debt.
\*   "mutant_prepare_all"         every frame prepares the whole flow.
\*   "mutant_slice_ignores_keys"  while rows are owed, frames run back to back
\*                                without reading the keys between them.
\*
\* Keys: with Keys = TRUE, the person presses keys; fx reads them between
\* frames, so a key waits for at most one frame, and a frame writes at most
\* one slice plus a screen (L8). The other configs keep Keys = FALSE, so their
\* state spaces do not grow.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS H, S, P, K, MaxLive, MaxVer, MaxGen, MaxChanges, MaxResets, Variant, Keys

ASSUME H \in Nat /\ S \in 2..10 /\ P \in 0..(S - 1) /\ K \in Nat
ASSUME MaxLive \in Nat /\ MaxVer \in 1..5 /\ MaxGen \in 1..3
ASSUME Keys \in BOOLEAN

VARIABLES
    screen,     \* the S terminal rows, top first
    sb,         \* native scrollback, oldest first
    pres,       \* shell rows still on screen above fx's first owned row
    preLost,    \* a reset cleared the scrollback, shell rows included
    ledger,     \* flow rows fx believes are in scrollback
    live,       \* live row versions in the store
    liveFinal,  \* live rows 1..liveFinal are final
    card,       \* a sent prompt shows as its card; the store has no entry yet
    prepLive,   \* live rows the last frame prepared
    paced,      \* mutant_pacing_flag only: the flag beside the ledger
    gen,        \* session generation (a session switch starts a new one)
    alt,        \* Ctrl+O owns the alternate screen
    framed,     \* the last action was a frame (no change since)
    written,    \* rows the last frame wrote
    prepared,   \* rows the last frame prepared
    resets,
    changes,
    idle,       \* frames in a row that published nothing
    phase,      \* "run" or "quit"
    key,        \* a key the person pressed waits to be read
    keyWork,    \* rows frames wrote while that key waited
    recovering, \* the last frame was cut; the next frame recovers from it
    liveSincePartial, \* the live view changed while fx recovers
    behind,     \* the cut frame, or one it recovers from, wrote rows behind the live view
    resetting   \* mutant_reset_resends only: a cut replay is sent again

vars == <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
          gen, alt, framed, written, prepared, resets, changes, idle, phase, key, keyWork,
          recovering, liveSincePartial, behind, resetting>>
keyVars == <<key, keyWork>>
recoveryVars == <<recovering, liveSincePartial, behind, resetting>>

Blank == <<"blank">>
Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b

PreRow(i) == <<"p", i>>
PreSeq == IF preLost THEN <<>> ELSE [i \in 1..P |-> PreRow(i)]
History == [i \in 1..H |-> <<"h", gen, i>>]
LiveRows == [j \in 1..Len(live) |-> <<"l", gen, j, live[j]>>]
CardSeq == IF card THEN <<<<"c", gen>>>> ELSE <<>>
\* What the store holds, and what the live view must show.
Flow == History \o LiveRows
ViewFlow == Flow \o CardSeq
\* What a frame that prepared only `n` live rows can paint.
PaintedFlow(n) == History \o SubSeq(LiveRows, 1, Min(n, Len(live))) \o CardSeq

IsFlowRow(r) == r[1] = "h" \/ r[1] = "l"
IsHistoryRow(r) == r[1] = "h"
Owned == S - pres
\* Rows between what fx published and the live view's top.
Gap == Max(0, Len(ViewFlow) - Owned - ledger)
\* A row may reach scrollback: history always, a live row once final, a card never.
Releasable(i) == ViewFlow[i][1] = "h" \/ (ViewFlow[i][1] = "l" /\ ViewFlow[i][3] <= liveFinal)
RECURSIVE RelRun(_, _)
RelRun(i, n) == IF n = 0 \/ i > Len(ViewFlow) THEN 0
                ELSE IF ~Releasable(i) THEN 0 ELSE 1 + RelRun(i + 1, n - 1)
\* Releasable rows right after the published ones, at most the gap.
RelGap == RelRun(ledger + 1, Gap)

\* The rows a view of `rows` rows shows of flow `fl`: its last rows, blank above.
ViewOf(fl, rows) == [i \in 1..rows |->
    IF Len(fl) - rows + i >= 1 THEN fl[Len(fl) - rows + i] ELSE Blank]
Viewport(rows) == ViewOf(ViewFlow, rows)

\* Writes `rows` from screen row `cur` down; past the bottom each row scrolls
\* the top row into scrollback first.
RECURSIVE Write(_, _, _, _)
Write(scr, back, cur, rows) ==
    IF rows = <<>> THEN <<scr, back>>
    ELSE IF cur <= S
        THEN Write([scr EXCEPT ![cur] = Head(rows)], back, cur + 1, Tail(rows))
        ELSE Write(Append(Tail(scr), Head(rows)), Append(back, Head(scr)), S + 1, Tail(rows))

\* Paints the view of `fl` over every owned row; shell rows above stay.
PaintFrom(scr, p, fl) ==
    [i \in 1..S |-> IF i <= p THEN scr[i] ELSE ViewOf(fl, S - p)[i - p]]

\* The screen at the catch-up point: the catch-up before this design shows
\* history there.
HistoryWindow(scr, p, at) ==
    [i \in 1..S |-> IF i <= p THEN scr[i]
                   ELSE IF at + (i - p) <= Len(ViewFlow) THEN ViewFlow[at + (i - p)] ELSE Blank]

\* What a frame prepares: the history rows of its slice, the live rows and
\* the card; or the whole flow.
PrepareCost(slice) ==
    IF Variant = "mutant_prepare_all" THEN Len(ViewFlow)
    ELSE Len(SelectSeq(slice, IsHistoryRow)) + Len(live) + Len(CardSeq)

Init ==
    /\ screen = [i \in 1..S |-> IF i <= P THEN PreRow(i) ELSE Blank]
    /\ sb = <<>>
    /\ pres = P
    /\ preLost = FALSE
    /\ ledger = 0
    /\ live = <<>>
    /\ liveFinal = 0
    /\ card = FALSE
    /\ prepLive = 0
    /\ paced = TRUE
    /\ gen = 1
    /\ alt = FALSE
    /\ framed = FALSE
    /\ written = 0
    /\ prepared = 0
    /\ resets = 0
    /\ changes = 0
    /\ idle = 0
    /\ phase = "run"
    /\ key = FALSE
    /\ keyWork = 0
    /\ recovering = FALSE
    /\ liveSincePartial = FALSE
    /\ behind = FALSE
    /\ resetting = FALSE

\* A frame moves the debt: in the design whenever rows are owed. Only a
\* planted bug clears `paced`: the pacing flag, or a debt the anchor does
\* not record (`history_catchup_pending` in the code).
CanMoveDebt == paced

\* fx reads the keys between frames: a frame never follows one that ran
\* while a key waited, until the key is read.
KeysRead == ~(key /\ keyWork > 0) \/ (Variant = "mutant_slice_ignores_keys" /\ Gap > 0)

\* A recovery frame that keeps the receipt it started from: it paints the
\* live view, writes nothing, and stays recovering.
RecoverHolds ==
    /\ Variant = "mutant_recover_holds" /\ recovering /\ liveSincePartial
    /\ screen' = PaintFrom(screen, pres, ViewFlow)
    /\ framed' = TRUE /\ written' = 0 /\ prepared' = PrepareCost(<<>>) /\ prepLive' = Len(live)
    /\ keyWork' = IF key THEN keyWork ELSE 0
    /\ idle' = idle + 1
    /\ UNCHANGED <<sb, pres, ledger, preLost, live, liveFinal, card, paced, gen, alt, resets,
                   changes, phase, key>> /\ UNCHANGED recoveryVars

\* One frame. It publishes `pub` rows: it writes them and S more from fx's
\* first owned row; the S rows left on screen are painted over. The frame
\* after a cut one recovers from it and runs even with no change; rows that
\* landed meanwhile are live rows like any other, so it ends the recovery
\* (`recovery_tracks_semantic_progress` in `src/ui/transcript/runtime.zig`).
Frame ==
    /\ phase = "run" /\ ~resetting
    /\ KeysRead
    /\ ~alt \/ Variant = "mutant_alt_write"
    \* A frame runs for a change, to recover from a cut frame, or when it can
    \* move the debt.
    /\ \/ ~framed
       \/ recovering
       \/ /\ Gap > 0 /\ CanMoveDebt
          /\ (Variant \in {"main", "mutant_spin", "mutant_publish_mutable"} \/ Min(K, RelGap) > 0)
    /\ IF Variant = "mutant_recover_holds" /\ recovering /\ liveSincePartial THEN RecoverHolds ELSE
       LET pub == CASE Variant = "main" -> Gap
                    [] Variant = "mutant_publish_mutable" -> Min(K, Gap)
                    [] ~CanMoveDebt -> 0
                    [] OTHER -> Min(K, RelGap)
           slice == SubSeq(ViewFlow, ledger + 1, Min(Len(ViewFlow), ledger + pub + S))
           start == IF Variant = "mutant_start_below_top" THEN Min(S, pres + 2) ELSE pres + 1
           res == Write(screen, sb, start, slice)
           scrolled == Len(res[2]) - Len(sb)
           p2 == Max(0, pres - scrolled)
           counted == IF Variant = "mutant_count_written" THEN Len(slice)
                      ELSE Max(0, Len(slice) - S)
           painted == IF Variant = "mutant_stale_prepare" THEN PaintedFlow(prepLive) ELSE ViewFlow
       IN
       /\ ledger' = ledger + counted
       /\ framed' = TRUE
       /\ written' = Len(slice)
       /\ keyWork' = IF key THEN keyWork + Len(slice) ELSE 0
       /\ prepared' = PrepareCost(slice)
       /\ prepLive' = Len(live)
       /\ idle' = IF counted = 0 THEN idle + 1 ELSE 0
       /\ IF alt
          THEN \* the slice went to the alternate screen
               UNCHANGED <<screen, sb, pres>>
          ELSE /\ sb' = res[2]
               /\ pres' = p2
               /\ screen' = IF Variant = "current" /\ Gap > 0
                            THEN HistoryWindow(res[1], p2, ledger + counted)
                            ELSE PaintFrom(res[1], p2, painted)
       /\ recovering' = FALSE /\ liveSincePartial' = FALSE /\ behind' = FALSE /\ UNCHANGED resetting
       \* mutant_recut_drops_behind: the recovery commits the rows the view
       \* passed with no debt recorded, so no later frame moves them.
       /\ paced' = IF Variant = "mutant_recut_drops_behind" /\ recovering /\ ~behind /\ liveSincePartial
                   THEN FALSE ELSE paced
       /\ UNCHANGED <<preLost, live, liveFinal, card, gen, alt, resets, changes, phase, key>>

\* A frame the terminal took only part of (a slow or full terminal): it
\* wrote the slice's first c rows. fx's commit receipt reports the rows that
\* scrolled, and the recovery repaints the screen. The ledger moves only by
\* the rows the terminal took, and the rows after them stay owed
\* (`TranscriptRecoveryReceipt.history_catchup_pending` in the code).
\* A recovery frame can be cut too, also after the last slice (Gap = 0): it
\* owes what the frame it recovers from owed (`history_behind_live_view` in
\* the code).
FramePartial ==
    /\ phase = "run" /\ KeysRead /\ ~alt /\ ~resetting
    /\ (Gap > 0 /\ CanMoveDebt) \/ recovering
    /\ LET pub == Min(K, RelGap)
           slice == SubSeq(ViewFlow, ledger + 1, Min(Len(ViewFlow), ledger + pub + S))
       \* c = Len(slice): every row reached the terminal, and the cut fell in
       \* the repaint after them.
       IN \E c \in 0..Len(slice):
            LET res == Write(screen, sb, pres + 1, SubSeq(slice, 1, c))
                scrolled == Len(res[2]) - Len(sb)
                p2 == Max(0, pres - scrolled)
                applied == scrolled - (pres - p2)
                \* mutant_partial_scrolls_screen: the recovery scrolls a row
                \* of the screen out for a row the slice still owed.
                k == IF Variant = "mutant_partial_scrolls_screen" /\ pub > applied /\ p2 < S
                     THEN 1 ELSE 0
            IN /\ sb' = res[2] \o SubSeq(res[1], p2 + 1, p2 + k)
               /\ pres' = p2
               /\ ledger' = ledger + k + (CASE Variant = "mutant_partial_counts_plan" -> Max(0, Len(slice) - S)
                                        [] Variant = "mutant_partial_drops_debt" -> Gap
                                        [] OTHER -> applied)
               /\ screen' = PaintFrom(res[1], p2,
                                      IF Variant = "mutant_partial_moves_view"
                                      THEN ViewFlow \o [i \in 1..applied |-> Blank]
                                      ELSE ViewFlow)
               /\ framed' = TRUE
               /\ written' = c
               /\ keyWork' = IF key THEN keyWork + c ELSE 0
               /\ prepared' = PrepareCost(slice)
               /\ prepLive' = Len(live)
               /\ idle' = 0
               /\ recovering' = TRUE /\ liveSincePartial' = FALSE
               /\ behind' = IF Variant = "mutant_recut_drops_behind" THEN pub > 0
                            ELSE pub > 0 \/ (recovering /\ behind)
               /\ UNCHANGED resetting
    /\ UNCHANGED <<preLost, live, liveFinal, card, paced, gen, alt, resets, changes, phase, key>>

LiveChange(l2, f2, rebase) ==
    /\ phase = "run" /\ changes < MaxChanges
    /\ live' = l2 /\ liveFinal' = f2
    /\ changes' = changes + 1
    /\ framed' = FALSE
    /\ ledger' = IF Variant = "mutant_drop_debt" THEN ledger + Gap ELSE ledger
    /\ paced' = IF rebase /\ Variant = "mutant_pacing_flag" THEN FALSE ELSE paced
    /\ idle' = 0
    /\ liveSincePartial' = (liveSincePartial \/ recovering)
    /\ UNCHANGED <<screen, sb, pres, preLost, card, prepLive, gen, alt, written, prepared, resets, phase>>
    /\ UNCHANGED keyVars /\ UNCHANGED <<recovering, behind, resetting>>

\* A tool row, an assistant row, a subagent row, or steering.
LiveAppend == Len(live) < MaxLive /\ LiveChange(Append(live, 1), liveFinal, FALSE)
\* A status row replaced, streaming text, or Esc on a row that is not final.
\* Today such a replacement rebases the frame source.
LiveReplace == \E j \in (liveFinal + 1)..Len(live):
    live[j] < MaxVer /\ LiveChange([live EXCEPT ![j] = @ + 1], liveFinal, TRUE)
\* A row becomes final, in order (the finality floor).
LiveFinalize == liveFinal < Len(live) /\ LiveChange(live, liveFinal + 1, FALSE)

\* A prompt is sent (the first, or a second one): it shows as its card.
Submit ==
    /\ phase = "run" /\ changes < MaxChanges /\ ~card /\ Len(live) < MaxLive
    /\ card' = TRUE /\ changes' = changes + 1 /\ framed' = FALSE /\ idle' = 0
    /\ liveSincePartial' = (liveSincePartial \/ recovering)
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, prepLive, paced,
                   gen, alt, written, prepared, resets, phase>> /\ UNCHANGED keyVars /\ UNCHANGED <<recovering, behind, resetting>>
\* The store adopts the prompt: its entry replaces the card.
Adopt ==
    /\ phase = "run" /\ card
    /\ card' = FALSE /\ live' = Append(live, 1) /\ framed' = FALSE /\ idle' = 0
    /\ liveSincePartial' = (liveSincePartial \/ recovering)
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, liveFinal, prepLive, paced,
                   gen, alt, written, prepared, resets, changes, phase>> /\ UNCHANGED keyVars /\ UNCHANGED <<recovering, behind, resetting>>

\* A theme change repaints the screen; the rows keep their identity.
Theme == phase = "run" /\ changes < MaxChanges /\ changes' = changes + 1 /\ framed' = FALSE /\ idle' = 0
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, written, prepared, resets, phase>> /\ UNCHANGED keyVars /\ UNCHANGED recoveryVars

\* A resize keeps main's one-frame replay: it clears the scrollback and
\* writes every releasable row above the live view, then the live view.
Resize ==
    /\ phase = "run" /\ ~alt /\ resets < MaxResets
    /\ LET n == RelRun(1, Max(0, Len(ViewFlow) - S))
       IN /\ sb' = SubSeq(ViewFlow, 1, n)
          /\ ledger' = n
          /\ screen' = [i \in 1..S |-> IF n + i <= Len(ViewFlow) THEN ViewFlow[n + i] ELSE Blank]
    /\ pres' = 0 /\ preLost' = TRUE
    /\ resets' = resets + 1 /\ framed' = FALSE /\ written' = 0 /\ prepared' = 0 /\ idle' = 0
    /\ prepLive' = Len(live)
    /\ recovering' = FALSE /\ liveSincePartial' = FALSE /\ behind' = FALSE /\ UNCHANGED resetting
    /\ UNCHANGED <<live, liveFinal, card, paced, gen, alt, changes, phase>> /\ UNCHANGED keyVars

\* A resize on a terminal that takes only part of a write: the one-frame
\* replay is cut. While its reset is pending every next frame would replay
\* the whole flow again from the start, so fx ends with its busy redraw
\* message, as before a cut could be recovered (`TerminalRedrawCut` in
\* `terminal_diff.recoverPartialFrame`). The same holds for a theme change,
\* whose replay is the same frame.
ResizeCut ==
    /\ phase = "run" /\ ~alt /\ ~resetting /\ resets < MaxResets
    /\ resets' = resets + 1
    /\ IF Variant = "mutant_reset_resends"
       THEN /\ resetting' = TRUE /\ idle' = 0
            /\ UNCHANGED <<framed, phase, recovering, liveSincePartial, behind>>
       ELSE /\ phase' = "quit"
            /\ UNCHANGED <<framed, idle>> /\ UNCHANGED recoveryVars
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, written, prepared, changes>> /\ UNCHANGED keyVars

\* mutant_reset_resends: the cut replay goes out again from the start and is
\* cut again; nothing changes between these frames.
ResetResend ==
    /\ phase = "run" /\ resetting
    /\ idle' = idle + 1
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, framed, written, prepared, resets, changes, phase>> /\ UNCHANGED keyVars
    /\ UNCHANGED recoveryVars

CtrlOOpen == phase = "run" /\ ~alt /\ alt' = TRUE /\ idle' = 0
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, framed, written, prepared, resets, changes, phase>> /\ UNCHANGED keyVars
    /\ UNCHANGED recoveryVars
CtrlOClose == alt /\ alt' = FALSE /\ framed' = FALSE /\ idle' = 0
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, written, prepared, resets, changes, phase>> /\ UNCHANGED keyVars
    /\ UNCHANGED recoveryVars

\* A session switch (or the relaunch after an update) clears the terminal and
\* starts the new session's fill.
SessionSwitch ==
    /\ phase = "run" /\ ~alt /\ gen < MaxGen
    /\ gen' = gen + 1 /\ live' = <<>> /\ liveFinal' = 0 /\ card' = FALSE /\ prepLive' = 0
    /\ paced' = TRUE
    /\ sb' = <<>> /\ screen' = [i \in 1..S |-> Blank] /\ pres' = 0 /\ preLost' = TRUE
    /\ ledger' = 0 /\ framed' = FALSE /\ written' = 0 /\ prepared' = 0 /\ idle' = 0
    /\ recovering' = FALSE /\ liveSincePartial' = FALSE /\ behind' = FALSE /\ UNCHANGED resetting
    /\ UNCHANGED <<alt, resets, changes, phase>> /\ UNCHANGED keyVars

\* The person presses a key, and fx reads it.
KeyPressed == Keys /\ phase = "run" /\ ~key /\ key' = TRUE /\ keyWork' = 0
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, framed, written, prepared, resets, changes, idle, phase>>
    /\ UNCHANGED recoveryVars
KeyHandled == key /\ key' = FALSE /\ keyWork' = 0
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, framed, written, prepared, resets, changes, idle, phase>>
    /\ UNCHANGED recoveryVars

Quit == phase = "run" /\ phase' = "quit"
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, framed, written, prepared, resets, changes, idle>> /\ UNCHANGED keyVars
    /\ UNCHANGED recoveryVars

Next == Frame \/ FramePartial \/ LiveAppend \/ LiveReplace \/ LiveFinalize \/ Submit \/ Adopt
     \/ Theme \/ Resize \/ CtrlOOpen \/ CtrlOClose \/ SessionSwitch \/ KeyPressed \/ KeyHandled \/ Quit
     \/ ResizeCut \/ ResetResend

\* Quit and ResizeCut, which end fx, are left out of the fair spec, so
\* liveness reads "while fx runs".
FairNext == Frame \/ FramePartial \/ LiveAppend \/ LiveReplace \/ LiveFinalize \/ Submit \/ Adopt
     \/ Theme \/ Resize \/ CtrlOOpen \/ CtrlOClose \/ SessionSwitch \/ KeyPressed \/ KeyHandled

Spec == Init /\ [][Next]_vars
FairSpec == Init /\ [][FairNext]_vars /\ SF_vars(Frame) /\ WF_vars(CtrlOClose)
    /\ WF_vars(LiveFinalize) /\ WF_vars(Adopt) /\ WF_vars(KeyHandled)

----------------------------------------------------------------------------
\* L1: scrollback holds the shell rows, then the flow from its first row, in
\* order, with no gap or repeat, and only final live rows.
ScrollbackOrdered ==
    \E n \in 0..Len(PreSeq), m \in 0..Len(Flow):
        /\ sb = SubSeq(PreSeq, 1, n) \o SubSeq(Flow, 1, m)
        /\ (m > 0 => n = Len(PreSeq))
        /\ \A i \in 1..m: Releasable(i)

\* L2: what fx counts as published is what the terminal holds.
LedgerExact == ledger = Len(SelectSeq(sb, IsFlowRow))

\* L3: after every frame the live view shows, card included, whatever is
\* owed above it.
LiveShown == (framed /\ ~alt /\ phase = "run") =>
    \A i \in (pres + 1)..S: screen[i] = Viewport(Owned)[i - pres]

\* L4: a frame writes at most its slice budget plus one screen.
FrameBudget == written <= K + S

\* L6: a frame that moved nothing is never followed by another one with no
\* change in between: a debt that cannot move must not spin frames.
NoBusyFrames == idle <= 1

\* L7: a frame prepares at most its slice and screen of history plus the live
\* rows and the card, never the whole history.
FramePrepareBound == prepared <= K + S + Len(live) + 1

\* L5: while fx runs, the history and every final row above the live view
\* reach scrollback.
Completes == <>[](Gap = 0 \/ RelGap = 0)

\* L8: a key waits for at most one frame, and so for at most one slice and
\* a screen of rows written.
KeyWaitsForOneSlice == key => keyWork <= K + S

TypeOK == /\ ledger \in Nat /\ pres \in 0..S /\ Len(screen) = S /\ prepLive \in Nat
          /\ key \in BOOLEAN /\ keyWork \in Nat
          /\ recovering \in BOOLEAN /\ liveSincePartial \in BOOLEAN /\ behind \in BOOLEAN
          /\ resetting \in BOOLEAN
=============================================================================
