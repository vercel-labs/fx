---- MODULE TraceFullDetailOrder ----
\* Checks one run of the real fx against FullDetailOrder: what Ctrl+O showed
\* live (ObservedLive) and after a resume (ObservedReplay), from
\* TraceData.tla, which drivers/full_detail/binary-to-spec.ts writes.
\*
\* TLC follows only behaviors whose events are all lines the live view
\* showed (OnObservedRun); the app can show a line above one it showed
\* before, so the events need not be a prefix of that view. NotTheRun is
\* violated exactly when the model reaches the run: the turn ended or fx
\* stopped, the live view shows every event, as the binary showed them, and
\* the resume shows what the binary showed. So a violation of NotTheRun is
\* the pass, and no violation means the model has no behavior that shows
\* what fx showed.
EXTENDS FullDetailOrder, TraceData

OnObservedRun ==
    /\ Len(events) <= Len(ObservedLive)
    /\ \A i \in 1..Len(events) : Has(ObservedLive, events[i])

NotTheRun ==
    ~((committed \/ crashed) /\ Len(live) = Len(events) /\ live = ObservedLive /\ replay = ObservedReplay)
====
