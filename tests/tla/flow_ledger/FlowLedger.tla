----------------------------- MODULE FlowLedger -----------------------------
\* A resumed history (startup, the session picker, a session switch, the
\* relaunch after an update) fills the terminal's scrollback a slice a frame
\* while a live turn shows and changes below it. One record, the ledger, owns
\* the boundary between the history written to scrollback and the live view.
\*
\* In the code (`src/ui/transcript/runtime.zig`), the ledger is the stable
\* commit anchor: `history_visual_offset` is what the terminal holds, the
\* rows from it to `visual_offset` are owed (`history_catchup_pending`), and
\* `flow_unwritten` marks a flow none of whose rows is written yet, as a new
\* runtime's flow is (Init: `ledger = 0`).
\* A slice is `history_bytes_per_frame` of the flow (`historySliceRows`).
\* The code meets L7 only for frames without a content change: a content
\* change projects the tool groups again only from the first one it changed
\* (`src/ui/transcript/derived/`), but its commit still copies the store and
\* the frozen prefix's key still reads every entry.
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
\* apply to it. A terminal that takes only part of the replay is owed its
\* tail, and fx plans no frame until the tail is out (ResizeCut,
\* RedrawDrain, OneFrameOwed).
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
\*   "keys_wait_one_slice" the design before KeyBeforeSlices: fx reads the
\*              keys between frames, so a key waits for the frame that ran
\*              when it came, slice and all.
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
\*                                sent again from the start in place of its
\*                                tail, and cut again, without end (busy
\*                                loop).
\*   "mutant_replay_keeps_receipt" a replay retried after a try the terminal
\*                                took no byte of keeps the ledger of the
\*                                receipt that try left, as if no row were in
\*                                scrollback.
\*   "mutant_replay_extra_line"   a replay whose screen is full moves down one
\*                                row more after the flow's last row than the
\*                                rows under it, so one more row scrolls into
\*                                scrollback than fx counts, while the screen
\*                                still shows the view (the cursor
\*                                stays on the transcript area's last row).
\*   "mutant_frame_while_owed"    the frames do not wait while the tail of a
\*                                cut replay is owed: one is planned, and its
\*                                rows queue behind that tail.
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
\*   "mutant_key_frame_slices"    a frame stops for a key that waits, but the
\*                                frame that shows the key writes a slice.
\*   "mutant_rewrite_drops_owed"  a source rewrite while a cut frame's receipt
\*                                owes rows gives the stable anchor no catch-up
\*                                for them, so no frame writes them.
\*   "mutant_rebase_drops_passed" a source rewrite while fx recovers from a cut
\*                                whose receipt owes nothing (scrollback has
\*                                reached its view) rebases the projection,
\*                                and the rows the view then passes get no
\*                                catch-up, so no frame writes them.
\*
\* Take: with Take > 0 the terminal is busy and takes at most Take rows of
\* each write (BusyFrame); a frame larger than that is cut, and the next one
\* resumes at the first row the terminal did not take whole. With Take = 0 a
\* cut is FramePartial's choice, and the cut frame's recovery repaint lands.
\* These variants model the busy terminal:
\*   "main_retry"                 the code before this step: the frame after a
\*                                cut repaints the whole band and starts its
\*                                append where the cut frame's append started.
\*   "mutant_band_whole"          the frame after a cut repaints the whole band.
\*   "mutant_resume_at_base"      the frame after a cut starts its append where
\*                                the cut frame's append started, so rows the
\*                                cut scrolled out are written again.
\*   "mutant_distrust_written"    every row has a cell whose width terminals
\*                                disagree on, and a cut makes fx distrust
\*                                every row the cut frame wrote, not only the
\*                                one the cut fell in: the next frame starts
\*                                again at the first of them.
\*   "mutant_append_past_cut"     the frame after a cut trusts that the band
\*                                holds the rows the cut frame planned, and
\*                                appends the rows after them below it before
\*                                it repaints the band.
\*   "mutant_rewrite_trusted"     after a live row was replaced (LiveReplace)
\*                                while the screen still shows its old
\*                                version, the frame after a cut trusts the
\*                                rows on screen by their identity alone, as
\*                                if the rewrite were on screen (fx checks
\*                                the rows against the shadow instead:
\*                                `src/ui/transcript/screen_proof.zig`): it
\*                                does not send them again, so the old version
\*                                scrolls into scrollback.
\*   "mutant_defer_forever"       after the transcript area gets shorter while
\*                                fx recovers (AreaShrink), the recovery waits
\*                                for a view its progress can reach: each frame
\*                                paints the view, writes nothing, and stays
\*                                recovering (busy loop).
\*   "mutant_scroll_after_deferral" after a deferred frame painted the view
\*                                (DeferPaint), a later frame scrolls from the
\*                                recovery's progress, so the screen's top row,
\*                                a row of that view, reaches scrollback in
\*                                place of the first row still owed.
\*   "mutant_scroll_after_growback" as the code before the screen-top fact:
\*                                after a deferred frame painted the view, the
\*                                area grows back (GrowBack), so the next view
\*                                is above the painted one, and that frame
\*                                scrolls from the recovery's progress.
\*   "mutant_cut_defer_trusted"    as the code before the screen-top fact: a
\*                                deferred frame cut in its paint (CutDeferPaint)
\*                                leaves its first rows on screen, but only a
\*                                whole deferred frame counts as one, so the next
\*                                frame scrolls from the recovery's progress.
\*   "mutant_cut_top_trusted"      a deferred frame cut
\*                                in its paint before the area's top row was
\*                                whole (CutDeferPaintTop) counts as one that
\*                                painted nothing, so the next frame scrolls
\*                                that half-painted row from the progress.
\*   "mutant_shadow_lost_trusted"  a deferred paint the terminal took
\*                                whole while fx's shadow failed to follow it
\*                                (ShadowLostPaint) keeps the screen top it
\*                                had, so the next frame scrolls the view's top
\*                                row from the progress.
\*   "mutant_rebase_keeps_top"     a retention rebase while fx
\*                                recovers (RetainWhileRecovering) moves every
\*                                row of the receipt but the screen top, whose
\*                                old row can then pass for the progress's.
\*
\* Keys: with Keys = TRUE, the person presses keys. A frame stops for a key
\* that waits, and the frame that shows it writes no slice, so no key waits
\* behind one (L11). Before this design fx read the keys between frames, so
\* a key waited for at most one frame, and a frame writes at most one slice
\* plus a screen (L8). The other configs keep Keys = FALSE, so their state
\* spaces do not grow.
\*
\* Launch: fx asks the terminal where the cursor is, so its first row is the
\* row below the shell's text (`launch_cursor.zig`, read before the first
\* frame in `app_lifecycle.finishLaunchViewport`). Without the answer fx
\* puts its first row at the footer row, so the blank rows between the
\* shell's text and that row count as the shell's and scroll into
\* scrollback above fx (`invented`). Only these variants model the launch;
\* the others start with it settled, so their state spaces do not grow:
\*   "launch_design"        never waits for the answer before the first frame:
\*                          when no answer has arrived yet, fx draws a
\*                          provisional first frame (`ProvisionalFirstFrame`)
\*                          without scrolling, and reanchors right below the
\*                          shell's text when a late answer arrives
\*                          (`LateCursorReply`); only a terminal that never
\*                          answers leaves fx to guess, and fx traces it.
\*   "mutant_launch_no_reanchor" draws provisionally without waiting, but
\*                          forgets to reanchor when a late answer arrives.
\*   "launch_main"          the code before it: fx stopped waiting 100 ms
\*                          after a query it sent late, guessed, and traced
\*                          nothing.
\*   "mutant_launch_silent" waits as the design does, but guesses without
\*                          the trace.
\* The theme probe's query goes out after the cursor query and ends with a
\* device attributes fence. Terminals answer in order, so once the fence
\* comes (`fenced`) an answer that has not come never will, and the design
\* stops waiting (`WaitEndsAtFence`):
\*   "launch_before_fence"  the code before it: the fence does not end the
\*                          wait, which runs on to cursor_reply_deadline_ms.
\*   "mutant_fence_drops_answer" checks for the fence before it reads the
\*                          answer that came in the same read, so it guesses
\*                          though the terminal answered.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS H, S, P, K, MaxLive, MaxVer, MaxGen, MaxChanges, MaxResets, Variant, Keys, Take

ASSUME H \in Nat /\ S \in 2..10 /\ P \in 0..(S - 1) /\ K \in Nat
ASSUME MaxLive \in Nat /\ MaxVer \in 1..5 /\ MaxGen \in 1..3
ASSUME Keys \in BOOLEAN /\ Take \in Nat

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
    keyOwed,    \* fx read a key, and no frame showed it yet
    shownSlice, \* slice rows the last frame that showed a key wrote
    recovering, \* the last frame was cut; the next frame recovers from it
    liveSincePartial, \* the live view changed while fx recovers
    behind,     \* the cut frame, or one it recovers from, wrote rows behind the live view
    owed,       \* rows of a cut replay the terminal has not taken yet
    cut,        \* Take > 0: a busy terminal cut the last frame; the screen holds what it took
    base,       \* Take > 0: the ledger when the frame that started the recovery began
    shrunk,     \* the transcript area got shorter while fx recovers
    screenTop,  \* what the area's top row shows: "progress", the row after the
                \* ledger; "view", a row of the view a deferred frame painted; or
                \* "cut_view", one a deferred frame cut in its paint left there;
                \* "cut_top", a row such a cut left half painted; or "unknown",
                \* a screen the shadow could not follow. The mutants alone use
                \* "lost_as_progress" and "stale_as_progress".
                \* Every paint sets it; fx reads it from the shadow
                \* (`TranscriptRuntime.screenProofRun` in
                \* `src/ui/transcript/runtime.zig`).
    grown,      \* the area grew back after a deferred paint
    launch,     \* "asking" or "provisional" until fx reads the cursor answer, then "known" or "guessed"
    invented,   \* blank rows above fx's first row that fx counts as the shell's
    answered,   \* the terminal answered within cursor_reply_deadline_ms
    traced,     \* fx traced `launch_cursor_unknown`
    fenced      \* the theme probe's fence came

vars == <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
          gen, alt, framed, written, prepared, resets, changes, idle, phase, key, keyWork,
          keyOwed, shownSlice, recovering, liveSincePartial, behind, owed, cut, base, shrunk, screenTop, grown,
          launch, invented, answered, traced, fenced>>
keyVars == <<key, keyWork, keyOwed, shownSlice>>
recoveryVars == <<recovering, liveSincePartial, behind, owed, cut, base, shrunk, screenTop, grown>>
launchVars == <<launch, invented, answered, traced, fenced>>

Blank == <<"blank">>
\* A row a busy terminal took only part of.
Damaged == <<"x">>
Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b
LaunchModeled == Variant \in {"launch_main", "launch_design", "mutant_launch_silent",
                              "launch_before_fence", "mutant_fence_drops_answer",
                              "mutant_launch_no_reanchor"}
\* The variants where the fence ends the wait.
FenceEndsWait == Variant \in {"launch_design", "mutant_fence_drops_answer", "mutant_launch_no_reanchor"}
\* The variants where the first frame draws provisionally without waiting.
LaunchNonBlocking == Variant \in {"launch_design", "mutant_launch_no_reanchor"}

PreRow(i) == <<"p", i>>
\* The rows fx counts as the shell's: its text, then any blank rows fx
\* invented below it at launch.
PreSeq == IF preLost THEN <<>> ELSE [i \in 1..P |-> PreRow(i)] \o [i \in 1..invented |-> Blank]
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
    /\ keyOwed = FALSE
    /\ shownSlice = 0
    /\ recovering = FALSE
    /\ liveSincePartial = FALSE
    /\ behind = FALSE
    /\ owed = 0
    /\ cut = FALSE
    /\ base = 0
    /\ shrunk = FALSE
    /\ screenTop = "progress"
    /\ grown = FALSE
    /\ launch = IF LaunchModeled THEN "asking" ELSE "known"
    /\ invented = 0
    /\ answered = FALSE
    /\ traced = FALSE
    /\ fenced = FALSE

\* A frame moves the debt: in the design whenever rows are owed. Only a
\* planted bug clears `paced`: the pacing flag, or a debt the anchor does
\* not record (`history_catchup_pending` in the code).
CanMoveDebt == paced

\* The design (KeyBeforeSlices): a frame stops for a key that waits, before
\* it writes, so no frame runs until fx reads it, and the frame that shows
\* it writes no slice (`render_request.input_awaits_frame`). The variants
\* before it read the keys between frames, so a key waits for at most the
\* one frame that ran when it came: main, keys_wait_one_slice (the code
\* before the design), and mutant_slice_ignores_keys, whose frames run back
\* to back without reading the keys.
KeysYield == Variant \notin {"main", "keys_wait_one_slice", "mutant_slice_ignores_keys"}

\* The rows a frame may publish from the debt, `pub`, while a key fx read
\* waits for it: none in the design. mutant_key_frame_slices stops for a
\* key that waits, but the frame that shows it still writes its slice.
KeyPub(pub) == IF KeysYield /\ keyOwed /\ Variant # "mutant_key_frame_slices" THEN 0 ELSE pub

\* fx reads the keys between frames: a frame never follows one that ran
\* while a key waited, until the key is read. In the design no frame runs
\* while a key waits.
KeysRead == IF KeysYield THEN ~key
            ELSE ~(key /\ keyWork > 0) \/ (Variant = "mutant_slice_ignores_keys" /\ Gap > 0)

\* mutant_defer_forever: the recovery waits for a view its progress can
\* reach, which never comes.
DefersForever == Variant = "mutant_defer_forever" /\ recovering /\ shrunk

\* mutant_scroll_after_deferral: once rows landed after the deferred frame
\* and the view fits again, the frame scrolls from the recovery's progress:
\* the screen's top row, a row of the deferred view, scrolls out and counts as
\* the next owed row.
\* mutant_scroll_after_growback and mutant_cut_defer_trusted scroll the same
\* way where the code before the screen-top fact did: after the area grew
\* back, or after a deferred frame cut in its paint.
ScrollsAfterDeferral ==
    /\ recovering /\ ~framed
    /\ CASE Variant = "mutant_scroll_after_deferral" -> screenTop = "view"
         [] Variant = "mutant_scroll_after_growback" -> screenTop = "view" /\ grown
         [] Variant = "mutant_cut_defer_trusted" -> screenTop = "cut_view"
         [] Variant = "mutant_cut_top_trusted" -> screenTop = "cut_top"
         [] Variant = "mutant_shadow_lost_trusted" -> screenTop = "lost_as_progress"
         [] Variant = "mutant_rebase_keeps_top" -> screenTop = "stale_as_progress"
         [] OTHER -> FALSE

\* fx knows the screen's top row does not follow its progress: in the design
\* after any deferred paint, whole or cut; in mutant_cut_defer_trusted not
\* after a cut below the area's top row, and in mutant_cut_top_trusted not
\* after a cut in that row.
ScreenOffProgress ==
    screenTop \in CASE Variant = "mutant_cut_defer_trusted" -> {"view", "cut_top", "unknown"}
                   [] Variant = "mutant_cut_top_trusted" -> {"view", "cut_view", "unknown"}
                   [] OTHER -> {"view", "cut_view", "cut_top", "unknown"}

\* A recovery frame that keeps the receipt it started from: it paints the
\* live view, writes nothing, and stays recovering.
RecoverHolds ==
    /\ Variant = "mutant_recover_holds" /\ recovering /\ liveSincePartial
    /\ screen' = PaintFrom(screen, pres, ViewFlow)
    /\ framed' = TRUE /\ written' = 0 /\ prepared' = PrepareCost(<<>>) /\ prepLive' = Len(live)
    /\ keyWork' = IF key THEN keyWork ELSE 0
    /\ keyOwed' = FALSE /\ shownSlice' = 0
    /\ idle' = idle + 1
    /\ UNCHANGED <<sb, pres, ledger, preLost, live, liveFinal, card, paced, gen, alt, resets,
                   changes, phase, key>> /\ UNCHANGED recoveryVars

\* One frame. It publishes `pub` rows: it writes them and S more from fx's
\* first owned row; the S rows left on screen are painted over. The frame
\* after a cut one recovers from it and runs even with no change; rows that
\* landed meanwhile are live rows like any other, so it ends the recovery
\* (`recovery_tracks_semantic_progress` in `src/ui/transcript/runtime.zig`).
\* A frame waits while a cut replay's tail is owed (OneFrameOwed). In
\* mutant_frame_while_owed, WholeFrame, BusyFrame, FramePartial and the
\* deferred paints do not wait, and a frame they plan meanwhile queues its
\* rows behind the tail.
FrameMayGo == owed = 0 \/ Variant = "mutant_frame_while_owed"

\* What fx owes after a frame of `rows` rows: they queue behind a tail
\* still owed.
OwedAfterFrame(rows) == IF owed > 0 THEN owed + rows ELSE owed

WholeFrame ==
    /\ Take = 0
    /\ phase = "run" /\ FrameMayGo
    /\ KeysRead
    /\ ~alt \/ Variant = "mutant_alt_write"
    /\ ~DefersForever /\ ~(ScrollsAfterDeferral /\ Gap > 0 /\ pres < S)
    \* A frame runs for a change, to recover from a cut frame, or when it can
    \* move the debt.
    /\ \/ ~framed
       \/ recovering /\ ~ScreenOffProgress
       \/ /\ Gap > 0 /\ CanMoveDebt
          /\ (Variant \in {"main", "mutant_spin", "mutant_publish_mutable"} \/ Min(K, RelGap) > 0)
    /\ IF Variant = "mutant_recover_holds" /\ recovering /\ liveSincePartial THEN RecoverHolds ELSE
       LET pub == KeyPub(CASE Variant = "main" -> Gap
                            [] Variant = "mutant_publish_mutable" -> Min(K, Gap)
                            [] ~CanMoveDebt -> 0
                            [] OTHER -> Min(K, RelGap))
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
       /\ keyOwed' = FALSE /\ shownSlice' = IF keyOwed THEN counted ELSE 0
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
       /\ recovering' = FALSE /\ liveSincePartial' = FALSE /\ behind' = FALSE /\ shrunk' = FALSE
       /\ screenTop' = "progress" /\ grown' = FALSE
       /\ owed' = OwedAfterFrame(Len(slice) + S)
       /\ UNCHANGED <<cut, base>>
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
    /\ Take = 0
    /\ phase = "run" /\ KeysRead /\ ~alt /\ FrameMayGo
    /\ (Gap > 0 /\ CanMoveDebt) \/ recovering
    /\ LET pub == KeyPub(Min(K, RelGap))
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
               /\ keyOwed' = FALSE /\ shownSlice' = IF keyOwed THEN applied ELSE 0
               /\ prepared' = PrepareCost(slice)
               /\ prepLive' = Len(live)
               /\ idle' = 0
               /\ recovering' = TRUE /\ liveSincePartial' = FALSE
               /\ behind' = IF Variant = "mutant_recut_drops_behind" THEN pub > 0
                            ELSE pub > 0 \/ (recovering /\ behind)
               /\ owed' = OwedAfterFrame(c + S)
               /\ UNCHANGED <<cut, base, shrunk, screenTop, grown>>
    /\ UNCHANGED <<preLost, live, liveFinal, card, paced, gen, alt, resets, changes, phase, key>>

\* The leading rows of `rows`, written from screen row `p` + 1, that `scr`
\* already shows there.
RECURSIVE OnScreenRun(_, _, _, _)
OnScreenRun(scr, p, rows, n) ==
    IF n >= Len(rows) \/ p + n + 1 > S THEN n
    ELSE IF scr[p + n + 1] = rows[n + 1] THEN OnScreenRun(scr, p, rows, n + 1) ELSE n

\* As OnScreenRun, but a row counts as shown when the screen holds any
\* version of it (mutant_rewrite_trusted only).
RECURSIVE OnScreenIdRun(_, _, _, _)
OnScreenIdRun(scr, p, rows, n) ==
    IF n >= Len(rows) \/ p + n + 1 > S THEN n
    ELSE IF SubSeq(scr[p + n + 1], 1, Min(3, Len(scr[p + n + 1]))) = SubSeq(rows[n + 1], 1, Min(3, Len(rows[n + 1])))
        THEN OnScreenIdRun(scr, p, rows, n + 1) ELSE n

\* The first row below the shell rows `p` where `scr` differs from `view`,
\* the view of its S - p rows, or S + 1.
FirstDiff(scr, p, view) ==
    LET d == {i \in (p + 1)..S: scr[i] # view[i - p]}
    IN IF d = {} THEN S + 1 ELSE CHOOSE i \in d: \A j \in d: i <= j

\* One frame on a busy terminal that takes at most Take rows of each write.
\* The frame sends its slice, written from fx's first owned row, then the
\* paint of the view. fx compares them with its shadow, which is what the
\* terminal took: the slice's leading rows the screen already shows are not
\* sent again, and the paint covers the rows from the first that differs
\* from the view to the bottom of the band. When there are more rows to send
\* than Take, the terminal takes Take of them whole and the next row, if it
\* is on screen, half (Damaged). The ledger counts the rows that scrolled
\* out, and the next frame resumes at the first row the terminal did not
\* take whole (`terminal_diff.recoverPartialFrame`, the receipt's endpoint
\* in `src/ui/transcript/runtime.zig`). A cut frame that changed nothing
\* the terminal holds made no progress (NoBusyFrames).
BusyFrame ==
    /\ Take > 0
    /\ phase = "run" /\ FrameMayGo /\ KeysRead /\ ~alt
    /\ ~DefersForever /\ ~(ScrollsAfterDeferral /\ Gap > 0 /\ pres < S)
    /\ \/ ~framed
       \/ recovering /\ ~ScreenOffProgress
       \* A frame cut in its paint asks for the frame that repairs it.
       \/ cut /\ screenTop \in {"cut_view", "cut_top"}
       \/ /\ Gap > 0 /\ CanMoveDebt /\ Min(K, RelGap) > 0
    \* Each value is bound once (\E over one value): TLC's liveness checks do
    \* not keep LET values, and Write would run again for each use.
    /\ LET pub == KeyPub(IF CanMoveDebt THEN Min(K, RelGap) ELSE 0)
           wholeBand == recovering /\ Variant \in {"main_retry", "mutant_band_whole"}
           from == IF recovering /\ Variant \in {"main_retry", "mutant_resume_at_base"}
                   THEN base ELSE ledger
           pastCut == recovering /\ Variant = "mutant_append_past_cut"
           rewriteTrusted == recovering /\ Variant = "mutant_rewrite_trusted"
           start == IF pastCut THEN S + 1 ELSE pres + 1
       IN
       \E slice \in {SubSeq(ViewFlow, from + 1, Min(Len(ViewFlow), ledger + pub + S))}:
       \E skip \in {IF wholeBand THEN 0
                     ELSE IF rewriteTrusted THEN OnScreenIdRun(screen, pres, slice, 0)
                     ELSE OnScreenRun(screen, pres, slice, 0)}:
       \* The leading rows fx does not send again stay as the screen shows them.
       \E rows \in {IF pastCut THEN SubSeq(slice, S - pres + 1, Len(slice))
                     ELSE IF rewriteTrusted THEN [i \in 1..Len(slice) |-> IF i <= skip THEN screen[pres + i] ELSE slice[i]]
                     ELSE slice}:
       \E full \in {Write(screen, sb, start, rows)}:
       \E fullP \in {Max(0, pres - (Len(full[2]) - Len(sb)))}:
       \E view \in {Viewport(S - fullP)}:
       \E paintFrom \in {IF wholeBand THEN fullP + 1 ELSE FirstDiff(full[1], fullP, view)}:
       LET lead == IF pastCut THEN 0 ELSE skip
           sliceOps == Len(rows) - lead
           paintOps == S - paintFrom + 1
           taken == Min(Take, sliceOps + paintOps)
           n == IF taken <= sliceOps THEN lead + taken ELSE Len(rows)
           m == taken - sliceOps
           isCut == sliceOps + paintOps > Take
       IN
       \E part \in {Write(screen, sb, start, SubSeq(rows, 1, n))}:
       LET scrolled == Len(part[2]) - Len(sb)
           p2 == Max(0, pres - scrolled)
           applied == scrolled - (pres - p2)
           half == CASE ~isCut -> 0
                     [] m <= 0 -> IF start + n <= S THEN start + n ELSE 0
                     [] OTHER -> IF paintFrom + m <= S THEN paintFrom + m ELSE 0
           \* The first row the frame wrote: the rows a cut makes
           \* mutant_distrust_written distrust start there.
           firstWritten == IF m <= 0 THEN Max(p2 + 1, pres + 1 + lead - scrolled) ELSE paintFrom
           distrusted(i) == isCut /\ Variant = "mutant_distrust_written" /\ i >= firstWritten
       IN
       \E scr2 \in {[i \in 1..S |->
                       IF i = half \/ distrusted(i) THEN Damaged
                       ELSE IF m > 0 /\ i >= paintFrom /\ i < paintFrom + m THEN view[i - fullP]
                       ELSE part[1][i]]}:
       /\ sb' = part[2] /\ pres' = p2 /\ screen' = scr2
       /\ ledger' = ledger + applied
       /\ framed' = TRUE
       /\ written' = taken
       /\ keyWork' = IF key THEN keyWork + taken ELSE 0
       /\ keyOwed' = FALSE /\ shownSlice' = IF keyOwed THEN applied ELSE 0
       /\ prepared' = PrepareCost(slice)
       /\ prepLive' = Len(live)
       /\ idle' = IF isCut THEN (IF scr2 = screen /\ part[2] = sb THEN idle + 1 ELSE 0)
                  ELSE IF applied = 0 THEN idle + 1 ELSE 0
       /\ recovering' = isCut /\ cut' = isCut
       /\ base' = IF isCut /\ ~recovering THEN ledger ELSE base
       /\ behind' = (isCut /\ (pub > 0 \/ (recovering /\ behind)))
       /\ liveSincePartial' = FALSE
       /\ shrunk' = (isCut /\ shrunk)
       \* A cut puts no row the deferred frame passed back on a screen.
       /\ screenTop' = IF isCut THEN screenTop ELSE "progress"
       /\ grown' = (isCut /\ grown)
       /\ owed' = OwedAfterFrame(sliceOps + paintOps)
       /\ UNCHANGED <<preLost, live, liveFinal, card, paced, gen, alt, resets, changes, phase, key>>

\* The transcript area gets one row shorter while fx recovers: a tool row
\* after raw rows adds a gap row above the footer, or a draft wraps the
\* composer. The view moves down past rows that no progress of the recovery
\* counts. A recovery defers its projection only while a later frame can
\* still move it to the view by scrolling; a deferred frame paints the view
\* without those rows, so from then they are owed behind the live view, and
\* the frames after it write them from the ledger as slices, as WholeFrame
\* and BusyFrame do (`TranscriptRuntime.screenProofRun` in
\* `src/ui/transcript/runtime.zig`). Rows keep their identity, so the
\* model's view, which ends at the flow's last row, does not change. Only
\* the busy-terminal configs (Take > 0) and mutant_defer_forever take this
\* step, so the other configs keep their state spaces.
AreaShrinks == Take > 0 \/ Variant \in {"mutant_defer_forever", "mutant_scroll_after_deferral",
                                       "mutant_scroll_after_growback", "mutant_cut_defer_trusted"}

AreaShrink ==
    /\ AreaShrinks
    /\ phase = "run" /\ ~alt /\ recovering /\ ~shrunk /\ changes < MaxChanges
    /\ shrunk' = TRUE /\ changes' = changes + 1 /\ framed' = FALSE /\ idle' = 0
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, written, prepared, resets, phase>> /\ UNCHANGED keyVars
    /\ UNCHANGED <<recovering, liveSincePartial, behind, owed, cut, base, screenTop, grown>>

\* The first frame after the area got shorter defers its projection: it
\* paints the view, which moved past rows no progress counts, and writes
\* nothing. Those rows are then on no screen, so the frames after it write
\* them from the ledger, as slices (`TranscriptRuntime.screenProofRun` in
\* `src/ui/transcript/runtime.zig`), whether or not the view fits again.
\* Its commit asks for no further frame, so the next one runs for a change
\* or for debt it can move.
DeferPaint ==
    /\ AreaShrinks /\ Variant # "mutant_defer_forever"
    /\ recovering /\ shrunk /\ screenTop = "progress"
    /\ phase = "run" /\ FrameMayGo /\ KeysRead /\ ~alt
    /\ screen' = PaintFrom(screen, pres, ViewFlow)
    /\ framed' = TRUE /\ written' = 0 /\ prepared' = PrepareCost(<<>>) /\ prepLive' = Len(live)
    /\ keyWork' = IF key THEN keyWork ELSE 0
    /\ keyOwed' = FALSE /\ shownSlice' = 0
    /\ idle' = idle + 1
    /\ screenTop' = "view"
    /\ UNCHANGED <<sb, pres, ledger, preLost, live, liveFinal, card, paced, gen, alt, resets,
                   changes, phase, key>>
    /\ owed' = OwedAfterFrame(S)
    /\ UNCHANGED <<recovering, liveSincePartial, behind, cut, base, shrunk, grown>>

\* The area grows back after a deferred frame painted the view: the draft
\* that wrapped the composer is sent, or the gap row goes. The next view is
\* then above the one the deferred frame painted, but the rows between the
\* progress and it are still on no screen: the screen's top row is a row of
\* the painted view (`TranscriptRuntime.screenProofRun` in
\* `src/ui/transcript/runtime.zig`).
GrowBack ==
    /\ AreaShrinks
    /\ phase = "run" /\ ~alt /\ recovering /\ screenTop # "progress" /\ ~grown /\ changes < MaxChanges
    /\ grown' = TRUE /\ shrunk' = FALSE /\ changes' = changes + 1 /\ framed' = FALSE /\ idle' = 0
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, written, prepared, resets, phase>> /\ UNCHANGED keyVars
    /\ UNCHANGED <<recovering, liveSincePartial, behind, owed, cut, base, screenTop>>

\* The first frame after the area got shorter defers its projection, and a
\* busy terminal cuts it in its paint, after the area's top row: that row
\* shows the view's first row, and the rows below it what they showed. The
\* screen's top row is a row of the view, not the row after the progress.
CutDeferPaint ==
    /\ AreaShrinks /\ Take > 0 /\ Variant # "mutant_defer_forever"
    /\ recovering /\ shrunk /\ screenTop = "progress" /\ pres < S
    /\ phase = "run" /\ FrameMayGo /\ KeysRead /\ ~alt
    /\ screen' = [i \in 1..S |-> IF i = pres + 1 THEN Viewport(S - pres)[1] ELSE screen[i]]
    /\ framed' = TRUE /\ written' = 1 /\ prepared' = PrepareCost(<<>>) /\ prepLive' = Len(live)
    /\ keyWork' = IF key THEN keyWork + 1 ELSE 0
    /\ keyOwed' = FALSE /\ shownSlice' = 0
    /\ idle' = IF screen' = screen THEN idle + 1 ELSE 0
    /\ screenTop' = "cut_view" /\ cut' = TRUE
    /\ UNCHANGED <<sb, pres, ledger, preLost, live, liveFinal, card, paced, gen, alt, resets,
                   changes, phase, key>>
    /\ owed' = OwedAfterFrame(S)
    /\ UNCHANGED <<recovering, liveSincePartial, behind, base, shrunk, grown>>

\* As CutDeferPaint, but the terminal took the paint only partway into the
\* area's top row: that row is part the row it showed, part the view's first
\* row, and no row is known there: the shadow proves none
\* (`src/ui/transcript/screen_proof.zig`).
CutDeferPaintTop ==
    /\ AreaShrinks /\ Take > 0 /\ Variant # "mutant_defer_forever"
    /\ recovering /\ shrunk /\ screenTop = "progress" /\ pres < S
    /\ phase = "run" /\ FrameMayGo /\ KeysRead /\ ~alt
    /\ screen' = [i \in 1..S |-> IF i = pres + 1 THEN Damaged ELSE screen[i]]
    /\ framed' = TRUE /\ written' = 1 /\ prepared' = PrepareCost(<<>>) /\ prepLive' = Len(live)
    /\ keyWork' = IF key THEN keyWork + 1 ELSE 0
    /\ keyOwed' = FALSE /\ shownSlice' = 0
    /\ idle' = IF screen' = screen THEN idle + 1 ELSE 0
    /\ screenTop' = "cut_top" /\ cut' = TRUE
    /\ UNCHANGED <<sb, pres, ledger, preLost, live, liveFinal, card, paced, gen, alt, resets,
                   changes, phase, key>>
    /\ owed' = OwedAfterFrame(S)
    /\ UNCHANGED <<recovering, liveSincePartial, behind, base, shrunk, grown>>

\* As DeferPaint, but fx's shadow fails to follow the frame the terminal
\* took whole, so fx does not know what the screen shows: no row is known at
\* the area's top: the shadow proves none
\* (`src/ui/transcript/screen_proof.zig`).
ShadowLostPaint ==
    /\ AreaShrinks /\ Variant # "mutant_defer_forever"
    /\ recovering /\ shrunk /\ screenTop = "progress"
    /\ phase = "run" /\ FrameMayGo /\ KeysRead /\ ~alt
    /\ screen' = PaintFrom(screen, pres, ViewFlow)
    /\ framed' = TRUE /\ written' = 0 /\ prepared' = PrepareCost(<<>>) /\ prepLive' = Len(live)
    /\ keyWork' = IF key THEN keyWork ELSE 0
    /\ keyOwed' = FALSE /\ shownSlice' = 0
    /\ idle' = idle + 1
    /\ screenTop' = IF Variant = "mutant_shadow_lost_trusted" THEN "lost_as_progress" ELSE "unknown"
    /\ UNCHANGED <<sb, pres, ledger, preLost, live, liveFinal, card, paced, gen, alt, resets,
                   changes, phase, key>>
    /\ owed' = OwedAfterFrame(S)
    /\ UNCHANGED <<recovering, liveSincePartial, behind, cut, base, shrunk, grown>>

ScrollFromProgress ==
    /\ ScrollsAfterDeferral /\ phase = "run" /\ owed = 0 /\ KeysRead /\ ~alt
    /\ pres < S /\ Gap > 0
    /\ sb' = Append(sb, screen[pres + 1])
    /\ ledger' = ledger + 1
    /\ screen' = PaintFrom(screen, pres, ViewFlow)
    /\ framed' = TRUE /\ written' = 1 /\ prepared' = PrepareCost(<<>>) /\ prepLive' = Len(live)
    /\ keyWork' = IF key THEN keyWork + 1 ELSE 0
    /\ keyOwed' = FALSE /\ shownSlice' = 0
    /\ idle' = 0
    /\ recovering' = FALSE /\ liveSincePartial' = FALSE /\ behind' = FALSE
    /\ shrunk' = FALSE /\ screenTop' = "progress" /\ grown' = FALSE
    /\ UNCHANGED <<pres, preLost, live, liveFinal, card, paced, gen, alt, resets, changes, phase, key,
                   owed, cut, base>>

DeferFrame ==
    /\ DefersForever /\ phase = "run" /\ owed = 0 /\ KeysRead /\ ~alt
    /\ screen' = PaintFrom(screen, pres, ViewFlow)
    /\ framed' = TRUE /\ written' = 0 /\ prepared' = PrepareCost(<<>>) /\ prepLive' = Len(live)
    /\ keyWork' = IF key THEN keyWork ELSE 0
    /\ keyOwed' = FALSE /\ shownSlice' = 0
    /\ idle' = idle + 1
    /\ UNCHANGED <<sb, pres, ledger, preLost, live, liveFinal, card, paced, gen, alt, resets,
                   changes, phase, key>> /\ UNCHANGED recoveryVars

Frame == WholeFrame \/ BusyFrame \/ DeferFrame \/ DeferPaint \/ CutDeferPaint \/ CutDeferPaintTop \/ ShadowLostPaint \/ ScrollFromProgress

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
    /\ UNCHANGED keyVars /\ UNCHANGED <<recovering, behind, owed, cut, base, shrunk, screenTop, grown>>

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
                   gen, alt, written, prepared, resets, phase>> /\ UNCHANGED keyVars /\ UNCHANGED <<recovering, behind, owed, cut, base, shrunk, screenTop, grown>>
\* The store adopts the prompt: its entry replaces the card.
Adopt ==
    /\ phase = "run" /\ card
    /\ card' = FALSE /\ live' = Append(live, 1) /\ framed' = FALSE /\ idle' = 0
    /\ liveSincePartial' = (liveSincePartial \/ recovering)
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, liveFinal, prepLive, paced,
                   gen, alt, written, prepared, resets, changes, phase>> /\ UNCHANGED keyVars /\ UNCHANGED <<recovering, behind, owed, cut, base, shrunk, screenTop, grown>>

\* A source rewrite while a cut frame's receipt owes rows: the store
\* rewrites the flow it holds (a notice replaces the last entry, a retint);
\* the rows keep their identity. The store reconciles the rewrite into the
\* receipt, whose owed rows become the stable anchor's catch-up
\* (`dropped_semantic_rows` and `history_catchup_pending` in
\* `src/ui/transcript/runtime.zig`), so a later frame still writes them.
\* A rewrite while the receipt owes nothing rebases the projection too, and
\* the rows that land after it move the view without scrolling; a commit
\* whose scrollback is behind its view owes those rows, whatever led there.
SourceRewrite ==
    /\ phase = "run" /\ changes < MaxChanges /\ recovering
    /\ changes' = changes + 1 /\ framed' = FALSE /\ idle' = 0
    /\ liveSincePartial' = TRUE
    /\ paced' = CASE Variant = "mutant_rewrite_drops_owed" /\ Gap > 0 -> FALSE
                  [] Variant = "mutant_rebase_drops_passed" /\ Gap = 0 -> FALSE
                  [] OTHER -> paced
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive,
                   gen, alt, written, prepared, resets, phase>> /\ UNCHANGED keyVars
    /\ UNCHANGED <<recovering, behind, owed, cut, base, shrunk, screenTop, grown>>

\* A theme change repaints the screen; the rows keep their identity.
Theme == phase = "run" /\ changes < MaxChanges /\ changes' = changes + 1 /\ framed' = FALSE /\ idle' = 0
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, written, prepared, resets, phase>> /\ UNCHANGED keyVars /\ UNCHANGED recoveryVars

\* A resize keeps main's one-frame replay: it clears the scrollback and
\* writes every releasable row above the live view, then the live view. The
\* replay is a frame, so it waits while a cut replay is still owed.
ReplayKeeping(keepsReceipt) ==
    /\ phase = "run" /\ ~alt /\ owed = 0 /\ resets < MaxResets
    /\ LET n == RelRun(1, Max(0, Len(ViewFlow) - S))
           \* The replay moves down exactly the rows under the flow's last
           \* row (`prepareResetReplayDocumentWithSkip` in
           \* `src/ui/transcript/painter.zig`); mutant_replay_extra_line
           \* moves down one more when the screen is full.
           extra == IF Variant = "mutant_replay_extra_line" /\ Len(ViewFlow) >= S /\ n < Len(ViewFlow) THEN 1 ELSE 0
       IN /\ sb' = SubSeq(ViewFlow, 1, n + extra)
          /\ ledger' = IF keepsReceipt THEN 0 ELSE n
          /\ screen' = [i \in 1..S |-> IF n + i <= Len(ViewFlow) THEN ViewFlow[n + i] ELSE Blank]
    /\ pres' = 0 /\ preLost' = TRUE
    /\ resets' = resets + 1 /\ framed' = FALSE /\ written' = 0 /\ prepared' = 0 /\ idle' = 0
    /\ prepLive' = Len(live)
    /\ recovering' = FALSE /\ liveSincePartial' = FALSE /\ behind' = FALSE /\ cut' = FALSE
    /\ shrunk' = FALSE /\ screenTop' = "progress" /\ grown' = FALSE
    /\ UNCHANGED base
    /\ UNCHANGED <<live, liveFinal, card, paced, gen, alt, changes, phase>> /\ UNCHANGED keyVars

Replay == ReplayKeeping(FALSE)

\* The rows the replay writes: the scrollback it writes again, then a screen.
ReplayRows == RelRun(1, Max(0, Len(ViewFlow) - S)) + S

\* A replay a busy terminal takes no byte of: nothing reaches the terminal,
\* fx keeps the reset pending, and the next frame is the replay again
\* (`src/ui/render_engine/terminal_diff.zig` retry at 0 accepted bytes). The
\* try changes nothing on the terminal, so the model takes it with its
\* retry, which lands whole or with its tail owed. The retry writes the
\* whole flow as a replay does, so its ledger is the rows it writes, not
\* those of the receipt the refused try left; mutant_replay_keeps_receipt
\* keeps that receipt's (`resolveTransitionTarget` in
\* `src/ui/transcript/runtime.zig`).
ReplayRefused ==
    /\ Take > 0
    /\ ReplayKeeping(Variant = "mutant_replay_keeps_receipt")
    /\ (owed' = 0 \/ \E k \in 1..ReplayRows : owed' = k)

Resize == Replay /\ owed' = 0

\* A resize on a terminal that takes only part of a write: the replay is
\* cut, and fx owes the terminal its unsent tail (`OwedBytes.oweFrameTail`
\* in `src/ui/transcript/io.zig`). The model writes the replay's rows at
\* once, since OwedQueue checks that owed bytes land whole and in order
\* (OwedInOrder): until the tail drains (RedrawDrain), the terminal holds
\* the replay's first rows. fx plans no frame, a second replay included,
\* while the tail is owed (OneFrameOwed, NoBusyFrames), so the screen's
\* laws wait for the frame after it. The same holds for a theme change,
\* whose replay is the same frame. fx once ended here instead, with its
\* busy redraw message; a replay the terminal took part of is
\* now drained and lands whole.
ResizeCut == Replay /\ \E k \in 1..ReplayRows : owed' = k

\* The terminal reads again and takes some of the cut replay's tail, with
\* no frame needed (`transcript_io.drainOwedBytes`). Once the last owed row
\* is out, the replay has landed whole and frames go on. In
\* mutant_reset_resends the tail is never sent: the whole replay is.
RedrawDrain ==
    /\ phase = "run" /\ owed > 0 /\ Variant # "mutant_reset_resends"
    /\ \E k \in 1..owed : owed' = owed - k
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, framed, written, prepared, resets, changes, idle, phase>> /\ UNCHANGED keyVars
    /\ UNCHANGED <<recovering, liveSincePartial, behind, cut, base, shrunk, screenTop, grown>>

\* mutant_reset_resends: the cut replay goes out again from its start in
\* place of its tail, and is cut again; nothing changes between these frames.
ResetResend ==
    /\ Variant = "mutant_reset_resends" /\ phase = "run" /\ owed > 0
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
    /\ phase = "run" /\ ~alt /\ owed = 0 /\ gen < MaxGen
    /\ gen' = gen + 1 /\ live' = <<>> /\ liveFinal' = 0 /\ card' = FALSE /\ prepLive' = 0
    /\ paced' = TRUE
    /\ sb' = <<>> /\ screen' = [i \in 1..S |-> Blank] /\ pres' = 0 /\ preLost' = TRUE
    /\ ledger' = 0 /\ framed' = FALSE /\ written' = 0 /\ prepared' = 0 /\ idle' = 0
    /\ recovering' = FALSE /\ liveSincePartial' = FALSE /\ behind' = FALSE /\ cut' = FALSE
    /\ shrunk' = FALSE /\ screenTop' = "progress" /\ grown' = FALSE
    /\ UNCHANGED <<owed, base>>
    /\ UNCHANGED <<alt, resets, changes, phase>> /\ UNCHANGED keyVars

\* The person presses a key, and fx reads it.
KeyPressed == Keys /\ phase = "run" /\ ~key /\ key' = TRUE /\ keyWork' = 0
    /\ UNCHANGED <<keyOwed, shownSlice>>
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, framed, written, prepared, resets, changes, idle, phase>>
    /\ UNCHANGED recoveryVars
\* In the design the key changes the composer, which a frame shows.
KeyHandled == key /\ key' = FALSE /\ keyWork' = 0 /\ keyOwed' = TRUE /\ UNCHANGED shownSlice
    /\ (IF KeysYield THEN framed' = FALSE /\ idle' = 0 ELSE UNCHANGED <<framed, idle>>)
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, written, prepared, resets, changes, phase>>
    /\ UNCHANGED recoveryVars

\* Retention drops rows before the progress from the flow while fx recovers.
\* Every visual row of the receipt moves with them (`receipt_rebase` in
\* `src/ui/transcript/runtime.zig`), so each fact about the screen holds;
\* the model's rows keep their identity, so nothing else changes. Only a
\* screen top off the progress can be told apart from a stale one.
RetainWhileRecovering ==
    /\ AreaShrinks
    /\ phase = "run" /\ ~alt /\ recovering /\ changes < MaxChanges
    /\ screenTop \in {"view", "cut_view", "cut_top", "unknown"}
    /\ changes' = changes + 1 /\ framed' = FALSE /\ idle' = 0
    /\ screenTop' = IF Variant = "mutant_rebase_keeps_top" THEN "stale_as_progress" ELSE screenTop
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, written, prepared, resets, phase>> /\ UNCHANGED keyVars
    /\ UNCHANGED <<recovering, liveSincePartial, behind, owed, cut, base, shrunk, grown>>

Quit == phase = "run" /\ phase' = "quit"
    /\ UNCHANGED <<screen, sb, pres, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, framed, written, prepared, resets, changes, idle>> /\ UNCHANGED keyVars
    /\ UNCHANGED recoveryVars

\* Launch. fx's first row goes where the terminal's answer puts it: the
\* row below the shell's text. Without an answer, fx puts it at the footer
\* row, the content bottom (here the screen's last row), and every blank row
\* between the shell's text and it counts as the shell's.
Guess(trace) ==
    /\ launch' = "guessed"
    /\ pres' = Max(P, S - 1)
    /\ invented' = Max(0, S - 1 - P)
    /\ traced' = trace

OthersUnchanged == UNCHANGED <<screen, sb, preLost, ledger, live, liveFinal, card, prepLive, paced,
                               gen, alt, framed, written, prepared, resets, changes, idle, phase>>
                   /\ UNCHANGED keyVars /\ UNCHANGED recoveryVars

\* First frame draws immediately without waiting for the launch cursor answer:
\* in `launch_design`, fx renders relative to the shell's cursor right below
\* the `P` shell rows (`pres' = P`), never overwriting shell text or inventing
\* blank rows (`terminal_diff.zig` `flushProvisionalRelativeFrame`). The mutant
\* draws at the absolute fallback row `Max(P, S - 1)` and forgets to reanchor.
ProvisionalFirstFrame ==
    /\ LaunchNonBlocking
    /\ launch = "asking" /\ ~fenced /\ sb = <<>>
    /\ LET provPres == IF Variant = "mutant_launch_no_reanchor" THEN Max(P, S - 1) ELSE P
           provOwned == S - provPres
       IN /\ launch' = "provisional"
          /\ pres' = provPres
          /\ screen' = [i \in 1..S |->
                IF i <= provPres THEN screen[i] ELSE Viewport(provOwned)[i - provPres]]
          /\ framed' = TRUE
          /\ written' = provOwned
          /\ prepared' = Len(live) + (IF card THEN 1 ELSE 0)
    /\ UNCHANGED <<sb, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, resets, changes, idle, phase, invented, answered, traced, fenced>>
    /\ UNCHANGED keyVars /\ UNCHANGED recoveryVars

\* The terminal answers at once (before the provisional first frame).
CursorReply ==
    /\ launch = "asking" /\ ~fenced
    /\ launch' = "known" /\ answered' = TRUE
    /\ UNCHANGED <<pres, invented, traced, fenced>> /\ OthersUnchanged

\* The answer comes after the 100 ms fx used to wait (or after the provisional
\* first frame), within cursor_reply_deadline_ms of the query. The design
\* reanchors right below the shell's text (`reanchorLaunchViewport`);
\* main had stopped waiting and guessed, silently.
LateCursorReply ==
    /\ launch \in {"asking", "provisional"} /\ ~fenced
    /\ answered' = TRUE
    /\ IF Variant = "launch_main"
       THEN Guess(FALSE) /\ UNCHANGED <<screen, framed, written, prepared>>
       ELSE IF Variant = "mutant_launch_no_reanchor" /\ launch = "provisional"
       THEN /\ launch' = "known"
            /\ invented' = Max(0, S - 1 - P)
            /\ UNCHANGED <<pres, traced, screen, framed, written, prepared>>
       ELSE /\ launch' = "known"
            /\ pres' = P
            /\ invented' = 0
            /\ screen' = IF launch = "provisional"
                         THEN [i \in 1..S |-> IF i <= P THEN PreRow(i) ELSE Viewport(S - P)[i - P]]
                         ELSE screen
            /\ framed' = IF launch = "provisional" THEN TRUE ELSE framed
            /\ written' = IF launch = "provisional" THEN S - P ELSE written
            /\ prepared' = IF launch = "provisional" THEN Len(live) + (IF card THEN 1 ELSE 0) ELSE prepared
            /\ UNCHANGED traced
    /\ UNCHANGED <<sb, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, resets, changes, idle, phase, fenced>>
    /\ UNCHANGED keyVars /\ UNCHANGED recoveryVars

\* No answer within cursor_reply_deadline_ms, as from a terminal that
\* ignores the query: fx traces `launch_cursor_unknown`; a relative provisional
\* launch (`launch_design` in `"provisional"`) keeps its shell-relative rows
\* with zero invented blank rows.
NoCursorReply ==
    /\ launch \in {"asking", "provisional"}
    /\ answered' = FALSE
    /\ IF Variant = "launch_design" /\ launch = "provisional"
       THEN /\ launch' = "guessed"
            /\ traced' = TRUE
            /\ UNCHANGED <<pres, invented>>
       ELSE Guess(Variant \in {"launch_design", "launch_before_fence", "mutant_fence_drops_answer", "mutant_launch_no_reanchor"})
    /\ UNCHANGED fenced /\ OthersUnchanged

\* The terminal ignores the cursor query and answers the theme probe's
\* later one, up to its fence (`theme_monitor.zig` `takeResponseFence`).
\* The answer can no longer come.
FenceFirst ==
    /\ launch \in {"asking", "provisional"} /\ ~fenced
    /\ fenced' = TRUE /\ answered' = FALSE
    /\ IF FenceEndsWait
       THEN IF Variant = "launch_design" /\ launch = "provisional"
            THEN /\ launch' = "guessed"
                 /\ traced' = TRUE
                 /\ UNCHANGED <<pres, invented>>
            ELSE Guess(TRUE)
       ELSE UNCHANGED <<launch, pres, invented, traced>>
    /\ OthersUnchanged

\* The answer and the fence come in one read. The answer stands before the
\* fence ends the wait, so fx knows its row.
AnswerThenFence ==
    /\ launch \in {"asking", "provisional"} /\ ~fenced
    /\ fenced' = TRUE /\ answered' = TRUE
    /\ IF Variant = "mutant_fence_drops_answer"
       THEN Guess(TRUE) /\ UNCHANGED <<screen, framed, written, prepared>>
       ELSE /\ launch' = "known"
            /\ pres' = P
            /\ invented' = 0
            /\ screen' = IF launch = "provisional"
                         THEN [i \in 1..S |-> IF i <= P THEN PreRow(i) ELSE Viewport(S - P)[i - P]]
                         ELSE screen
            /\ framed' = IF launch = "provisional" THEN TRUE ELSE framed
            /\ written' = IF launch = "provisional" THEN S - P ELSE written
            /\ prepared' = IF launch = "provisional" THEN Len(live) + (IF card THEN 1 ELSE 0) ELSE prepared
            /\ UNCHANGED traced
    /\ UNCHANGED <<sb, preLost, ledger, live, liveFinal, card, prepLive, paced,
                   gen, alt, resets, changes, idle, phase>>
    /\ UNCHANGED keyVars /\ UNCHANGED recoveryVars

LaunchStep == ProvisionalFirstFrame \/ CursorReply \/ LateCursorReply \/ NoCursorReply \/ FenceFirst \/ AnswerThenFence

\* Steady-state transitions run once launch has resolved (or after the
\* provisional first frame resolves).
Settled(A) == launch \in {"known", "guessed"} /\ A /\ UNCHANGED launchVars

Next == LaunchStep \/ Settled(Frame \/ FramePartial \/ LiveAppend \/ LiveReplace \/ LiveFinalize \/ Submit \/ Adopt
     \/ SourceRewrite \/ Theme \/ Resize \/ CtrlOOpen \/ CtrlOClose \/ SessionSwitch \/ KeyPressed \/ KeyHandled \/ Quit
     \/ ResizeCut \/ RedrawDrain \/ ResetResend \/ ReplayRefused \/ AreaShrink \/ GrowBack \/ RetainWhileRecovering)

\* Quit, which ends fx, is left out of the fair spec, so liveness reads
\* "while fx runs".
FairNext == LaunchStep \/ Settled(Frame \/ FramePartial \/ LiveAppend \/ LiveReplace \/ LiveFinalize \/ Submit \/ Adopt
     \/ SourceRewrite \/ Theme \/ Resize \/ CtrlOOpen \/ CtrlOClose \/ SessionSwitch \/ KeyPressed \/ KeyHandled
     \/ ResizeCut \/ RedrawDrain \/ ReplayRefused \/ AreaShrink \/ GrowBack \/ RetainWhileRecovering)

Spec == Init /\ [][Next]_vars
FairSpec == Init /\ [][FairNext]_vars /\ SF_vars(Settled(Frame)) /\ WF_vars(Settled(CtrlOClose))
    /\ WF_vars(Settled(LiveFinalize)) /\ WF_vars(Settled(Adopt)) /\ WF_vars(Settled(KeyHandled))
    /\ WF_vars(LaunchStep) /\ WF_vars(Settled(RedrawDrain))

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
\* owed above it; a frame a busy terminal cut shows it once the frames that
\* resume it end (CutRepaired).
LiveShown == (framed /\ ~alt /\ phase = "run" /\ ~cut) =>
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

\* L9: a frame a busy terminal cut is resumed until the terminal holds the
\* whole frame: each frame after the cut sends only what the terminal did
\* not take whole, so it gets there however little the terminal takes.
CutRepaired == cut ~> ~cut

\* L10: fx owes the terminal at most one frame: a cut replay's tail. It
\* plans no frame, a second replay included, until that tail is out
\* (`flushRequestedFrame` in `src/core/app/app_render_runtime.zig`), so
\* what it owes stays bounded however long the terminal reads nothing.
MaxFrameRows == Max(H + MaxLive + 1, S)
OneFrameOwed == owed <= MaxFrameRows

\* L8: a key waits for at most one frame, and so for at most one slice and
\* a screen of rows written.
KeyWaitsForOneSlice == key => keyWork <= K + S

\* L11: no key waits behind a history slice: no frame writes one while a
\* key waits to be read, and the frame that shows a key fx read writes
\* none; the next frame goes on with the debt.
KeyBeforeSlices == (key => keyWork = 0) /\ shownSlice = 0

\* L10: fx never writes a row it did not mean. Blank rows count as the
\* shell's only when the terminal did not answer within
\* cursor_reply_deadline_ms, and then fx traced `launch_cursor_unknown`.
NoInventedRows == invented > 0 => (~answered /\ traced)

\* fx never waits past the theme probe's fence for a cursor answer, which
\* the terminal would have sent before it.
WaitEndsAtFence == fenced => launch \notin {"asking", "provisional"}

TypeOK == /\ ledger \in Nat /\ pres \in 0..S /\ Len(screen) = S /\ prepLive \in Nat
          /\ launch \in {"asking", "provisional", "known", "guessed"} /\ invented \in Nat
          /\ answered \in BOOLEAN /\ traced \in BOOLEAN /\ fenced \in BOOLEAN
          /\ key \in BOOLEAN /\ keyWork \in Nat /\ keyOwed \in BOOLEAN /\ shownSlice \in Nat
          /\ recovering \in BOOLEAN /\ liveSincePartial \in BOOLEAN /\ behind \in BOOLEAN
          /\ owed \in Nat /\ cut \in BOOLEAN /\ base \in Nat /\ shrunk \in BOOLEAN
          /\ screenTop \in {"progress", "view", "cut_view", "cut_top", "unknown", "lost_as_progress", "stale_as_progress"} /\ grown \in BOOLEAN
=============================================================================
