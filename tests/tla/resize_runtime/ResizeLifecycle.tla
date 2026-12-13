------------------------- MODULE ResizeLifecycle -------------------------
\* The terminal resize lifecycle of the TUI (src/ui/resize_runtime.zig) and
\* the screen paint a busy terminal cut (src/ui/transcript/runtime.zig
\* `screen_paint_cut`).
\*
\* A resize signal makes the lifecycle dirty. fx reads the size
\* (observeDirtyResize): a new size paints a light frame at once and owes a
\* settled reflow (`pending_settled_width_reflow`), and fx's own size again
\* owes it too, as BounceRepaint describes; the settle
\* (settlePendingResize, applyResizeWithLayoutResolved) queues one terminal
\* reset, which waits for the frame that commits it
\* (acknowledgeFrameCommit(.reset)). An unreadable size marks the dimensions
\* invalid until a later signal brings a readable one back.
\*
\* Meanwhile a frame larger than one write of a busy terminal, such as the
\* approval screen, is cut: fx keeps the bytes the terminal took and later
\* resumes past them. Those bytes describe the screen only at the size they
\* were painted at.
\*
\* Constants choose the code:
\*   StaleCopy  observeDirtyResize decides with a copy of "a reset is queued"
\*              taken before the recovery from invalid dimensions settles
\*              (#4694, the review's B1). Without it, the read that recovers
\*              ends once the recovery settled the resize.
\*   TwoFlags   branches read the owed-reflow flag to mean "a reset is
\*              queued", as after #4665.
\*   NoRebase   a settle while a reset is queued requests a second reset
\*              instead of moving the queued one (before #4694).
\*   CutDrop    where fx drops the kept paint besides a requested reset:
\*              "never" (#4694, the review's B2), "observe" (when fx reads a
\*              size other than the one the paint was cut at, or an
\*              unreadable one), "signal" (when a resize signal arrives,
\*              #4746), "signal_read" (when a resize signal arrives and when
\*              any read of the size finds one other than fx's layout, or an
\*              unreadable one: readTerminalLayout), "signal_observe" (as
\*              "signal_read", but the settle's read does not drop it).
\*   Coalesce   two signals can reach fx as one read of the size, as when a
\*              terminal goes to another size and back before fx reads it.
\*   Drift      the terminal can change size, or stop reporting one, with no
\*              signal while a read of the size is due, so fx sees it only
\*              when it reads the size.
\*   BounceRepaint  what a read that finds fx's own size again, with no
\*              settled reflow outstanding, owes the screen: "none" (nothing,
\*              before the fix), "read" (the settled replay, but not when the
\*              read recovers from an unreadable size), "every" (the settled
\*              replay on every such read). A signal means the terminal had
\*              another size at some moment, and it may have reflowed or
\*              scrolled the screen at that size: Ghostty moves the top rows
\*              into history when the rows shrink and adds blank rows at the
\*              bottom when they grow back. Only a committed reset repaints
\*              the whole screen at fx's layout.
\*   ResumeRead how fx reads the size when it continues after Ctrl+Z
\*              (resumeTerminalAfterJobControl): "read" takes a size fx draws
\*              as the layout and holds frames at one it cannot
\*              (adoptResumedLayout); "keep" keeps the dimensions flag as it
\*              was, and the layout at a size fx cannot draw (before
\*              FXC-3729); "none" leaves Ctrl+Z out.
\*
\* fx draws no frame while the dimensions are invalid
\* (flushRequestedFrame), and NoFrameAtBad says no frame commits at a size fx
\* read as one it cannot draw.
EXTENDS Naturals

CONSTANTS Geo, Bad, Init, MaxSignals, StaleCopy, TwoFlags, NoRebase, CutDrop, Coalesce, Drift,
          BounceRepaint, ResumeRead

VARIABLES
    term,          \* the terminal's size now (Bad: unreadable)
    layout,        \* fx's layout
    dirty,         \* a signal waits to be read (resize_dirty)
    fresh,         \* the observation was taken since the last signal
    owed,          \* pending_settled_width_reflow
    obs,           \* pending_resize_observation: its phase, or "none"
    obsGeo,        \* the size the observation holds
    resetPending,  \* terminal_reset_pending
    invalid,       \* terminal_dimensions_invalid
    cut,           \* the size a kept cut paint was painted at, or "none"
    cutStale,      \* the terminal's size changed since that paint
    signals,       \* signals so far
    requests,      \* resets requested since the last reset commit
    lightOverReset,\* a light frame was painted while a reset waited
    badResume,     \* a paint resumed past bytes the terminal no longer shows
    painted,       \* the approval screen is whole on the terminal
    unread,        \* a size change no signal announced is not read yet
    screenOff,     \* the terminal had another size since the last reset
                   \* commit, so its screen may not match fx's frame
    badFrame,      \* a frame committed at a size fx read as one it cannot draw
    resumeReset    \* the reset a resume requested; the code keeps it in the
                   \* same terminal_reset_pending, so the next frame is a reset

vars == <<term, layout, dirty, fresh, owed, obs, obsGeo, resetPending, invalid,
          cut, cutStale, signals, requests, lightOverReset, badResume, painted, unread,
          screenOff, badFrame, resumeReset>>

Phases == {"none", "live", "settle_pending", "reset_queued"}

TypeOK ==
    /\ term \in Geo \cup {Bad}
    /\ layout \in Geo /\ obsGeo \in Geo
    /\ obs \in Phases
    /\ cut \in Geo \cup {"none"}
    /\ {dirty, fresh, owed, resetPending, invalid, cutStale, lightOverReset, badResume, painted, unread,
        screenOff, badFrame, resumeReset} \subseteq BOOLEAN
    /\ requests \in Nat /\ signals \in Nat
    /\ BounceRepaint \in {"none", "read", "every"}
    /\ ResumeRead \in {"none", "keep", "read"}

\* The one fact "a settled reset is queued" (settledResetQueued).
Queued == obs = "reset_queued" /\ resetPending
\* What the code reads for it.
QueuedRead == IF TwoFlags THEN obs = "reset_queued" ELSE Queued
Outstanding == IF TwoFlags THEN owed ELSE owed \/ Queued
OutstandingWith(ow) == IF TwoFlags THEN ow ELSE ow \/ Queued

\* The owed flag after a read that finds fx's own size again
\* (render_requests.oweSettledReplay in observeDirtyResize). `rec`: the read
\* recovers from invalid dimensions.
OwedOnSameSize(rec) ==
    owed \/ (~Outstanding /\ (BounceRepaint = "every" \/ (BounceRepaint = "read" /\ ~rec)))

Idle == ~dirty /\ ~owed /\ obs = "none" /\ ~invalid

DropsOnSignal == CutDrop \in {"signal", "signal_read", "signal_observe"}
\* Whether the read on `path` ("observe" or "settle") drops the kept paint
\* when it finds a size other than fx's layout, or an unreadable one.
DropsOnRead(path) == CutDrop = "signal_read" \/ (CutDrop = "signal_observe" /\ path = "observe")

\* The kept paint after fx reads size g on `path`: "observe" drops it when g
\* is not the size it was cut at; a read that drops drops it when g is not
\* fx's layout.
CutAfterRead(g, path) ==
    IF cut # "none" /\ ((CutDrop = "observe" /\ cut # g) \/ (DropsOnRead(path) /\ g # layout))
    THEN "none" ELSE cut
StaleAfterRead(g, path) == IF CutAfterRead(g, path) = "none" THEN FALSE ELSE cutStale
\* The kept paint after a read that finds no readable size.
CutAfterBad(path) == IF CutDrop = "observe" \/ DropsOnRead(path) THEN "none" ELSE cut

Init_ ==
    /\ term = Init /\ layout = Init /\ obsGeo = Init
    /\ dirty = FALSE /\ fresh = FALSE /\ owed = FALSE /\ obs = "none"
    /\ resetPending = FALSE /\ invalid = FALSE
    /\ cut = "none" /\ cutStale = FALSE
    /\ signals = 0 /\ requests = 0
    /\ lightOverReset = FALSE /\ badResume = FALSE
    /\ painted = FALSE
    /\ unread = FALSE
    /\ screenOff = FALSE
    /\ badFrame = FALSE /\ resumeReset = FALSE

\* The terminal changes size (or keeps it, for a duplicate signal) and fx's
\* signal handler marks the lifecycle dirty. Without Coalesce a signal waits
\* until fx read the last one. A signal at the size the terminal has is also a
\* bounce to another size and back that fx reads once, so the screen may no
\* longer match fx's frame.
Signal ==
    /\ signals < MaxSignals
    /\ Coalesce \/ ~dirty
    /\ \E g \in Geo \cup {Bad}:
        /\ term' = g
        /\ dirty' = TRUE /\ fresh' = FALSE
        /\ IF DropsOnSignal
           THEN cut' = "none" /\ cutStale' = FALSE
           ELSE cut' = cut /\ cutStale' = (cutStale \/ (cut # "none" /\ g # term))
    /\ signals' = signals + 1
    /\ painted' = FALSE
    /\ screenOff' = TRUE
    /\ UNCHANGED <<layout, owed, obs, obsGeo, resetPending, invalid, requests, lightOverReset, badResume, unread,
                   badFrame, resumeReset>>

\* The terminal changes size, or stops reporting one, with no signal while
\* a read of the size is due (settlePendingResize or observeDirtyResize).
\* fx sees it only at that read, so no paint resumes before it: fx cannot
\* know of a change that nothing announced.
DriftStep ==
    /\ Drift /\ signals < MaxSignals /\ (dirty \/ owed)
    /\ \E g \in (Geo \cup {Bad}) \ {term}:
        /\ term' = g
        /\ cutStale' = (cutStale \/ cut # "none")
    /\ unread' = TRUE /\ painted' = FALSE /\ screenOff' = TRUE
    /\ signals' = signals + 1
    /\ UNCHANGED <<layout, dirty, fresh, owed, obs, obsGeo, resetPending, invalid, cut,
                   requests, lightOverReset, badResume, badFrame, resumeReset>>

\* applyResizeWithLayoutResolved(settled = true) at size g, as a record of
\* the fields it sets. `rec`: fx recovers from invalid dimensions. `ph`: the
\* observation's phase. `ow`: the owed flag it reads.
Settled(g, rec, ph, ow) ==
    LET changed == g # layout
        queued == ~NoRebase /\ ~TwoFlags /\ ph = "reset_queued" /\ resetPending
        replay == OutstandingWith(ow) \/ rec \/ changed
        request == ~queued /\ (ow \/ changed)
    IN IF ~replay
       THEN [layout |-> layout, invalid |-> invalid, obs |-> ph, owed |-> ow,
             resetPending |-> resetPending, requests |-> requests, cut |-> cut]
       ELSE [layout |-> g, invalid |-> FALSE,
             obs |-> IF ow \/ queued THEN "reset_queued" ELSE ph,
             owed |-> FALSE,
             resetPending |-> resetPending \/ request,
             requests |-> IF request THEN requests + 1 ELSE requests,
             cut |-> IF request THEN "none" ELSE cut]

Unchanged(ow) ==
    [layout |-> layout, invalid |-> invalid, obs |-> obs, owed |-> ow,
     resetPending |-> resetPending, requests |-> requests, cut |-> cut]

\* observeDirtyResize.
Observe ==
    /\ dirty /\ ~(Queued /\ fresh)
    /\ IF term = Bad
       THEN /\ invalid' = TRUE
            /\ obs' = IF Outstanding THEN obs ELSE "none"
            /\ dirty' = FALSE
            /\ cut' = CutAfterBad("observe")
            /\ cutStale' = IF cut' = "none" THEN FALSE ELSE cutStale
            /\ UNCHANGED <<layout, owed, obsGeo, resetPending, requests, lightOverReset, fresh>>
       ELSE LET g == term
                early == QueuedRead
            IN IF g = layout /\ invalid /\ ~StaleCopy
               THEN \* The recovery settles the resize, and the read ends there.
                    LET s == Settled(g, TRUE, obs, OwedOnSameSize(TRUE)) IN
                    /\ layout' = s.layout /\ invalid' = s.invalid /\ owed' = s.owed
                    /\ resetPending' = s.resetPending /\ requests' = s.requests
                    /\ obs' = s.obs /\ dirty' = FALSE
                    /\ cut' = IF s.cut = "none" THEN "none" ELSE CutAfterRead(g, "observe")
                    /\ cutStale' = IF cut' = "none" THEN FALSE ELSE cutStale
                    /\ UNCHANGED <<obsGeo, fresh, lightOverReset>>
               ELSE IF g = layout
               THEN LET s == IF invalid THEN Settled(g, TRUE, obs, OwedOnSameSize(TRUE))
                             ELSE Unchanged(OwedOnSameSize(FALSE))
                        \* The fact, read after the recovery settled.
                        nowQueued == s.obs = "reset_queued" /\ s.resetPending
                        q == IF StaleCopy THEN early
                             ELSE IF TwoFlags THEN s.obs = "reset_queued" ELSE nowQueued
                        out == IF TwoFlags THEN s.owed ELSE s.owed \/ nowQueued
                    IN /\ layout' = s.layout /\ invalid' = s.invalid /\ owed' = s.owed
                       /\ resetPending' = s.resetPending /\ requests' = s.requests
                       /\ obs' = IF out
                                 THEN IF q THEN "reset_queued"
                                      ELSE IF s.obs = "settle_pending" THEN "settle_pending" ELSE "live"
                                 ELSE "none"
                       /\ obsGeo' = IF out THEN g ELSE obsGeo
                       /\ dirty' = (out /\ q)
                       /\ fresh' = (out /\ q)
                       /\ cut' = IF s.cut = "none" THEN "none" ELSE CutAfterRead(g, "observe")
                       /\ cutStale' = IF cut' = "none" THEN FALSE ELSE cutStale
                       /\ UNCHANGED lightOverReset
               ELSE /\ obs' = IF early THEN "reset_queued" ELSE "live"
                    /\ obsGeo' = g
                    /\ cut' = CutAfterRead(g, "observe") /\ cutStale' = StaleAfterRead(g, "observe")
                    /\ IF early
                       THEN /\ dirty' = TRUE /\ fresh' = TRUE
                            /\ UNCHANGED <<layout, owed, invalid, resetPending, requests, lightOverReset>>
                       ELSE \* The light frame of the new size.
                            /\ layout' = g /\ owed' = TRUE /\ invalid' = FALSE
                            /\ dirty' = FALSE /\ fresh' = TRUE
                            /\ lightOverReset' = (lightOverReset \/ resetPending)
                            /\ UNCHANGED <<resetPending, requests>>
    /\ unread' = FALSE
    /\ UNCHANGED <<term, signals, badResume, painted, screenOff, badFrame, resumeReset>>

\* settlePendingResize: once the debounce ends, for a queued observation
\* taken since the last signal, or for an owed reflow.
Settle ==
    /\ \/ dirty /\ Queued /\ fresh
       \/ ~dirty /\ owed
    /\ LET ph == IF obs = "none" THEN "live" ELSE obs
           og == IF obs = "none" THEN layout ELSE obsGeo
       IN IF term = Bad
          THEN /\ invalid' = TRUE /\ dirty' = FALSE
               /\ cut' = CutAfterBad("settle")
               /\ cutStale' = IF cut' = "none" THEN FALSE ELSE cutStale
               /\ UNCHANGED <<layout, owed, obs, obsGeo, resetPending, requests, lightOverReset, fresh>>
          ELSE IF term # og
          THEN LET q == QueuedRead IN
               /\ obs' = IF q THEN "reset_queued" ELSE "live"
               /\ obsGeo' = term
               /\ cut' = CutAfterRead(term, "settle") /\ cutStale' = StaleAfterRead(term, "settle")
               /\ IF q
                  THEN /\ dirty' = TRUE /\ fresh' = TRUE
                       /\ UNCHANGED <<layout, owed, invalid, resetPending, requests, lightOverReset>>
                  ELSE /\ layout' = term /\ owed' = TRUE /\ invalid' = FALSE
                       /\ dirty' = FALSE /\ fresh' = TRUE
                       /\ lightOverReset' = (lightOverReset \/ resetPending)
                       /\ UNCHANGED <<resetPending, requests>>
          ELSE LET s == Settled(term, FALSE, ph, owed) IN
               /\ layout' = s.layout /\ invalid' = s.invalid /\ obs' = s.obs /\ owed' = s.owed
               /\ resetPending' = s.resetPending /\ requests' = s.requests
               /\ cut' = IF s.cut = "none" THEN "none" ELSE CutAfterRead(term, "settle")
               /\ cutStale' = IF cut' = "none" THEN FALSE ELSE cutStale
               /\ dirty' = FALSE
               /\ UNCHANGED <<obsGeo, lightOverReset, fresh>>
    /\ unread' = FALSE
    /\ UNCHANGED <<term, signals, badResume, painted, screenOff, badFrame, resumeReset>>

\* The light frame commits (pendingFrameCommit .light).
LightCommit ==
    /\ ~dirty /\ ~invalid /\ obs = "live" /\ owed /\ ~resetPending /\ ~resumeReset
    /\ obs' = "settle_pending"
    /\ badFrame' = (badFrame \/ (term = Bad /\ ~unread))
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obsGeo, resetPending, invalid, cut, cutStale,
                   signals, requests, lightOverReset, badResume, painted, unread, screenOff, resumeReset>>

\* A frame that carries the pending reset commits. A queued reset is
\* acknowledged (acknowledgeFrameCommit(.reset)); any committed frame clears
\* terminal_reset_pending. The reset repaints every row at fx's layout.
FrameCommit ==
    /\ ~dirty /\ ~invalid /\ (resetPending \/ resumeReset) /\ obs # "settle_pending"
    /\ resetPending' = FALSE /\ resumeReset' = FALSE /\ requests' = 0
    /\ screenOff' = FALSE
    /\ badFrame' = (badFrame \/ (term = Bad /\ ~unread))
    /\ obs' = IF obs = "reset_queued" THEN "none" ELSE obs
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obsGeo, invalid, cut, cutStale,
                   signals, lightOverReset, badResume, painted, unread>>

\* The busy terminal cuts the approval paint: fx keeps what it took.
PaintCut ==
    /\ ~painted /\ cut = "none" /\ ~dirty /\ ~unread /\ term \in Geo /\ term = layout
    /\ cut' = term /\ cutStale' = FALSE
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obs, obsGeo, resetPending, invalid,
                   signals, requests, lightOverReset, badResume, painted, unread, screenOff, badFrame,
                   resumeReset>>

\* The terminal takes the whole approval paint.
PaintWhole ==
    /\ ~painted /\ cut = "none" /\ ~dirty /\ ~unread /\ term \in Geo /\ term = layout
    /\ painted' = TRUE
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obs, obsGeo, resetPending, invalid,
                   cut, cutStale, signals, requests, lightOverReset, badResume, unread, screenOff,
                   badFrame, resumeReset>>

\* The terminal reads again and fx resumes the paint past the kept bytes.
PaintResume ==
    /\ cut # "none" /\ ~dirty /\ ~unread
    /\ badResume' = (badResume \/ cutStale)
    /\ cut' = "none" /\ cutStale' = FALSE
    /\ painted' = TRUE
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obs, obsGeo, resetPending, invalid,
                   signals, requests, lightOverReset, unread, screenOff, badFrame, resumeReset>>

\* Ctrl+Z stops fx and `fg` continues it. While fx is stopped the shell holds
\* the terminal, so a resize signals the shell, not fx, and fx reads the size
\* when it continues. It requests a reset, since the shell drew on the
\* screen, and the reset drops a kept cut paint.
Resume ==
    /\ ResumeRead # "none" /\ signals < MaxSignals
    /\ \E g \in Geo \cup {Bad}:
        /\ term' = g
        /\ layout' = IF g = Bad THEN layout ELSE g
        /\ invalid' = IF ResumeRead = "read" THEN g = Bad ELSE invalid
    /\ resumeReset' = TRUE
    /\ cut' = "none" /\ cutStale' = FALSE
    /\ unread' = FALSE /\ painted' = FALSE /\ screenOff' = TRUE
    /\ signals' = signals + 1
    /\ UNCHANGED <<dirty, fresh, owed, obs, obsGeo, resetPending, requests, lightOverReset, badResume,
                   badFrame>>

Progress == Observe \/ Settle \/ LightCommit \/ FrameCommit

Next == Signal \/ DriftStep \/ Resume \/ Progress \/ PaintCut \/ PaintResume \/ PaintWhole

Spec == Init_ /\ [][Next]_vars

\* fx keeps going: each step it can take, it takes. Signals are finite
\* (MaxSignals), as when a window drag ends.
FairSpec == Spec /\ WF_vars(Observe) /\ WF_vars(Settle) /\ WF_vars(LightCommit)
                 /\ WF_vars(FrameCommit) /\ WF_vars(PaintResume) /\ WF_vars(PaintWhole)

\* Every observation ends: while the terminal has a readable size, a
\* lifecycle that is not idle can always go on without a new signal, so it
\* never leaks and the approval can be answered once it settles.
NoStuck == (term \in Geo /\ ~Idle) => ENABLED Progress
\* One resize requests one reset: at most one per queued period.
OneReset == requests <= 1
\* No light frame is painted over a reset that waits.
NoLightOverReset == ~lightOverReset
\* A paint resumes only past bytes painted at the terminal's size now.
CutValid == ~badResume
\* No frame commits at a size fx read as one it cannot draw.
NoFrameAtBad == ~badFrame
\* Once the signals stop and the terminal has a readable size, the
\* lifecycle settles and the approval screen is whole, so it can be
\* answered.
SettlesAfterBurst == <>[](term \in Geo => (Idle /\ painted))
\* Once the signals stop and the terminal has a readable size, a committed
\* reset has repainted the whole screen since the terminal last had another
\* size, even one fx never read, so the footer is on the last row.
RepaintsAfterBurst == <>[](term \in Geo => ~screenOff)
=============================================================================
