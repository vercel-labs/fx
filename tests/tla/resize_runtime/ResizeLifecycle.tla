------------------------- MODULE ResizeLifecycle -------------------------
\* The terminal resize lifecycle of the TUI (src/ui/resize_runtime.zig) and
\* the screen paint a busy terminal cut (src/ui/transcript/runtime.zig
\* `screen_paint_cut`).
\*
\* A resize signal makes the lifecycle dirty. fx reads the size
\* (observeDirtyResize): a new size paints a light frame at once and owes a
\* settled reflow (`pending_settled_width_reflow`); the settle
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
\*              unreadable one), "signal" (when a resize signal arrives).
\*   Coalesce   two signals can reach fx as one read of the size, as when a
\*              terminal goes to another size and back before fx reads it.
EXTENDS Naturals

CONSTANTS Geo, Bad, Init, MaxSignals, StaleCopy, TwoFlags, NoRebase, CutDrop, Coalesce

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
    painted        \* the approval screen is whole on the terminal

vars == <<term, layout, dirty, fresh, owed, obs, obsGeo, resetPending, invalid,
          cut, cutStale, signals, requests, lightOverReset, badResume, painted>>

Phases == {"none", "live", "settle_pending", "reset_queued"}

TypeOK ==
    /\ term \in Geo \cup {Bad}
    /\ layout \in Geo /\ obsGeo \in Geo
    /\ obs \in Phases
    /\ cut \in Geo \cup {"none"}
    /\ {dirty, fresh, owed, resetPending, invalid, cutStale, lightOverReset, badResume, painted} \subseteq BOOLEAN
    /\ requests \in Nat /\ signals \in Nat

\* The one fact "a settled reset is queued" (settledResetQueued).
Queued == obs = "reset_queued" /\ resetPending
\* What the code reads for it.
QueuedRead == IF TwoFlags THEN obs = "reset_queued" ELSE Queued
Outstanding == IF TwoFlags THEN owed ELSE owed \/ Queued

Idle == ~dirty /\ ~owed /\ obs = "none" /\ ~invalid

\* The kept paint after fx reads size g: "observe" drops it when g is not
\* the size it was cut at.
CutAfterRead(g) == IF CutDrop = "observe" /\ cut # "none" /\ cut # g THEN "none" ELSE cut
StaleAfterRead(g) == IF CutAfterRead(g) = "none" THEN FALSE ELSE cutStale

Init_ ==
    /\ term = Init /\ layout = Init /\ obsGeo = Init
    /\ dirty = FALSE /\ fresh = FALSE /\ owed = FALSE /\ obs = "none"
    /\ resetPending = FALSE /\ invalid = FALSE
    /\ cut = "none" /\ cutStale = FALSE
    /\ signals = 0 /\ requests = 0
    /\ lightOverReset = FALSE /\ badResume = FALSE
    /\ painted = FALSE

\* The terminal changes size (or keeps it, for a duplicate signal) and fx's
\* signal handler marks the lifecycle dirty. Without Coalesce a signal waits
\* until fx read the last one.
Signal ==
    /\ signals < MaxSignals
    /\ Coalesce \/ ~dirty
    /\ \E g \in Geo \cup {Bad}:
        /\ term' = g
        /\ dirty' = TRUE /\ fresh' = FALSE
        /\ IF CutDrop = "signal"
           THEN cut' = "none" /\ cutStale' = FALSE
           ELSE cut' = cut /\ cutStale' = (cutStale \/ (cut # "none" /\ g # term))
    /\ signals' = signals + 1
    /\ painted' = FALSE
    /\ UNCHANGED <<layout, owed, obs, obsGeo, resetPending, invalid, requests, lightOverReset, badResume>>

\* applyResizeWithLayoutResolved(settled = true) at size g, as a record of
\* the fields it sets. `rec`: fx recovers from invalid dimensions. `ph`: the
\* observation's phase.
Settled(g, rec, ph) ==
    LET changed == g # layout
        queued == ~NoRebase /\ ~TwoFlags /\ ph = "reset_queued" /\ resetPending
        replay == Outstanding \/ rec \/ changed
        request == ~queued /\ (owed \/ changed)
    IN IF ~replay
       THEN [layout |-> layout, invalid |-> invalid, obs |-> ph, owed |-> owed,
             resetPending |-> resetPending, requests |-> requests, cut |-> cut]
       ELSE [layout |-> g, invalid |-> FALSE,
             obs |-> IF owed \/ queued THEN "reset_queued" ELSE ph,
             owed |-> FALSE,
             resetPending |-> resetPending \/ request,
             requests |-> IF request THEN requests + 1 ELSE requests,
             cut |-> IF request THEN "none" ELSE cut]

Unchanged(s) ==
    [layout |-> layout, invalid |-> invalid, obs |-> obs, owed |-> owed,
     resetPending |-> resetPending, requests |-> requests, cut |-> cut]

\* observeDirtyResize.
Observe ==
    /\ dirty /\ ~(Queued /\ fresh)
    /\ IF term = Bad
       THEN /\ invalid' = TRUE
            /\ obs' = IF Outstanding THEN obs ELSE "none"
            /\ dirty' = FALSE
            /\ cut' = IF CutDrop = "observe" THEN "none" ELSE cut
            /\ cutStale' = IF CutDrop = "observe" THEN FALSE ELSE cutStale
            /\ UNCHANGED <<layout, owed, obsGeo, resetPending, requests, lightOverReset, fresh>>
       ELSE LET g == term
                early == QueuedRead
            IN IF g = layout /\ invalid /\ ~StaleCopy
               THEN \* The recovery settles the resize, and the read ends there.
                    LET s == Settled(g, TRUE, obs) IN
                    /\ layout' = s.layout /\ invalid' = s.invalid /\ owed' = s.owed
                    /\ resetPending' = s.resetPending /\ requests' = s.requests
                    /\ obs' = s.obs /\ dirty' = FALSE
                    /\ cut' = IF s.cut = "none" THEN "none" ELSE CutAfterRead(g)
                    /\ cutStale' = IF cut' = "none" THEN FALSE ELSE cutStale
                    /\ UNCHANGED <<obsGeo, fresh, lightOverReset>>
               ELSE IF g = layout
               THEN LET s == IF invalid THEN Settled(g, TRUE, obs) ELSE Unchanged(0)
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
                       /\ cut' = IF s.cut = "none" THEN "none" ELSE CutAfterRead(g)
                       /\ cutStale' = IF cut' = "none" THEN FALSE ELSE cutStale
                       /\ UNCHANGED lightOverReset
               ELSE /\ obs' = IF early THEN "reset_queued" ELSE "live"
                    /\ obsGeo' = g
                    /\ cut' = CutAfterRead(g) /\ cutStale' = StaleAfterRead(g)
                    /\ IF early
                       THEN /\ dirty' = TRUE /\ fresh' = TRUE
                            /\ UNCHANGED <<layout, owed, invalid, resetPending, requests, lightOverReset>>
                       ELSE \* The light frame of the new size.
                            /\ layout' = g /\ owed' = TRUE /\ invalid' = FALSE
                            /\ dirty' = FALSE /\ fresh' = TRUE
                            /\ lightOverReset' = (lightOverReset \/ resetPending)
                            /\ UNCHANGED <<resetPending, requests>>
    /\ UNCHANGED <<term, signals, badResume, painted>>

\* settlePendingResize: once the debounce ends, for a queued observation
\* taken since the last signal, or for an owed reflow.
Settle ==
    /\ \/ dirty /\ Queued /\ fresh
       \/ ~dirty /\ owed
    /\ LET ph == IF obs = "none" THEN "live" ELSE obs
           og == IF obs = "none" THEN layout ELSE obsGeo
       IN IF term = Bad
          THEN /\ invalid' = TRUE /\ dirty' = FALSE
               /\ cut' = IF CutDrop = "observe" THEN "none" ELSE cut
               /\ cutStale' = IF CutDrop = "observe" THEN FALSE ELSE cutStale
               /\ UNCHANGED <<layout, owed, obs, obsGeo, resetPending, requests, lightOverReset, fresh>>
          ELSE IF term # og
          THEN LET q == QueuedRead IN
               /\ obs' = IF q THEN "reset_queued" ELSE "live"
               /\ obsGeo' = term
               /\ cut' = CutAfterRead(term) /\ cutStale' = StaleAfterRead(term)
               /\ IF q
                  THEN /\ dirty' = TRUE /\ fresh' = TRUE
                       /\ UNCHANGED <<layout, owed, invalid, resetPending, requests, lightOverReset>>
                  ELSE /\ layout' = term /\ owed' = TRUE /\ invalid' = FALSE
                       /\ dirty' = FALSE /\ fresh' = TRUE
                       /\ lightOverReset' = (lightOverReset \/ resetPending)
                       /\ UNCHANGED <<resetPending, requests>>
          ELSE LET s == Settled(term, FALSE, ph) IN
               /\ layout' = s.layout /\ invalid' = s.invalid /\ obs' = s.obs /\ owed' = s.owed
               /\ resetPending' = s.resetPending /\ requests' = s.requests
               /\ cut' = IF s.cut = "none" THEN "none" ELSE CutAfterRead(term)
               /\ cutStale' = IF cut' = "none" THEN FALSE ELSE cutStale
               /\ dirty' = FALSE
               /\ UNCHANGED <<obsGeo, lightOverReset, fresh>>
    /\ UNCHANGED <<term, signals, badResume, painted>>

\* The light frame commits (pendingFrameCommit .light).
LightCommit ==
    /\ ~dirty /\ obs = "live" /\ owed /\ ~resetPending
    /\ obs' = "settle_pending"
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obsGeo, resetPending, invalid, cut, cutStale,
                   signals, requests, lightOverReset, badResume, painted>>

\* A frame that carries the pending reset commits. A queued reset is
\* acknowledged (acknowledgeFrameCommit(.reset)); any committed frame clears
\* terminal_reset_pending.
FrameCommit ==
    /\ ~dirty /\ resetPending /\ obs # "settle_pending"
    /\ resetPending' = FALSE /\ requests' = 0
    /\ obs' = IF obs = "reset_queued" THEN "none" ELSE obs
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obsGeo, invalid, cut, cutStale,
                   signals, lightOverReset, badResume, painted>>

\* The busy terminal cuts the approval paint: fx keeps what it took.
PaintCut ==
    /\ ~painted /\ cut = "none" /\ ~dirty /\ term \in Geo /\ term = layout
    /\ cut' = term /\ cutStale' = FALSE
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obs, obsGeo, resetPending, invalid,
                   signals, requests, lightOverReset, badResume, painted>>

\* The terminal takes the whole approval paint.
PaintWhole ==
    /\ ~painted /\ cut = "none" /\ ~dirty /\ term \in Geo /\ term = layout
    /\ painted' = TRUE
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obs, obsGeo, resetPending, invalid,
                   cut, cutStale, signals, requests, lightOverReset, badResume>>

\* The terminal reads again and fx resumes the paint past the kept bytes.
PaintResume ==
    /\ cut # "none" /\ ~dirty
    /\ badResume' = (badResume \/ cutStale)
    /\ cut' = "none" /\ cutStale' = FALSE
    /\ painted' = TRUE
    /\ UNCHANGED <<term, layout, dirty, fresh, owed, obs, obsGeo, resetPending, invalid,
                   signals, requests, lightOverReset>>

Progress == Observe \/ Settle \/ LightCommit \/ FrameCommit

Next == Signal \/ Progress \/ PaintCut \/ PaintResume \/ PaintWhole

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
\* Once the signals stop and the terminal has a readable size, the
\* lifecycle settles and the approval screen is whole, so it can be
\* answered.
SettlesAfterBurst == <>[](term \in Geo => (Idle /\ painted))
=============================================================================
