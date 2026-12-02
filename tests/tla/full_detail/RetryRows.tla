---- MODULE RetryRows ----
\* How Ctrl+O names the failed turn calls of one model request, live and
\* after a resume.
\*
\* The request goes out as try 1. A send fails, answers, or is cancelled. After
\* a failure the recovery module either resends on its own once a wait ends
\* (try N + 1), or needs the user, whose answer sends the next try; or fx
\* sends again inside the same try without the module, as after a
\* compaction. Esc can end the request at any point, and fx can die at any
\* point.
\*
\* The rule: a failed call says "retrying (try N)" when the request's next
\* send is try N and the module made it on its own; any other failed call is
\* an error. fx saves a failed call before the module decides, and the
\* session log never rewrites a record, so the send that retries it keeps N
\* on its own first record, and a replay reads the label from there
\* (`full_transcript_metadata.savedNextTry`). Live, the failed call waits
\* until that send starts, or until the module says it sends nothing on its
\* own, and then shows (`orchestrator.zig` `CallRows`). A record of any other
\* outcome shows at once.
\*
\* Planted bugs, one constant each:
\*   ShowAtFailure    the live row shows the module's plan when it decides,
\*                    so Esc in the wait leaves "retrying" live and an
\*                    error in a replay (fx before this)
\*   StaleStamp       a send fx makes inside a try keeps the try of the
\*                    module's last own resend (fx before this)
\*   UnstampedCancel  a send cancelled on the wire saves no try (fx before
\*                    this)
EXTENDS Naturals, Sequences

CONSTANTS MaxSends, ShowAtFailure, StaleStamp, UnstampedCancel

ASSUME MaxSends \in Nat \ {0}
ASSUME ShowAtFailure \in BOOLEAN /\ StaleStamp \in BOOLEAN /\ UnstampedCancel \in BOOLEAN

VARIABLES
    stage,      \* "wire", "decide", "wait", "ask", "inner", "ended", "crashed"
    try,        \* the module's try number of the latest send
    planned,    \* the module's own resend no send has taken yet, or 0
    lastOwn,    \* the try of the module's last own resend, for StaleStamp
    stamp,      \* the try the send on the wire gives its first record, or 0
    wireOwn,    \* the send on the wire is the module's own resend
    sends,      \* sends so far
    recs,       \* saved records in order: [o, resent, try, own]
    live,       \* rows Ctrl+O showed, in order: [i, label]
    waiting     \* index of a failed record not shown yet, or 0

vars == <<stage, try, planned, lastOwn, stamp, wireOwn, sends, recs, live, waiting>>

Init ==
    /\ stage = "wire"
    /\ try = 1
    /\ planned = 0
    /\ lastOwn = 0
    /\ stamp = 0
    /\ wireOwn = FALSE
    /\ sends = 1
    /\ recs = <<>>
    /\ live = <<>>
    /\ waiting = 0

Running == stage \notin {"ended", "crashed"}

Row(i, label) == [i |-> i, label |-> label]

\* Shows the waiting failed call with `label`; nothing when none waits.
ShowWaiting(label) ==
    IF waiting = 0 THEN live ELSE Append(live, Row(waiting, label))

\* The send on the wire settles with a record of outcome `o`.
Settle(o, resent) ==
    recs' = Append(recs, [o |-> o, resent |-> resent, try |-> try, own |-> wireOwn])

Fail ==
    /\ stage = "wire"
    /\ Settle("fail", stamp)
    /\ stamp' = 0
    /\ waiting' = Len(recs) + 1
    /\ stage' = "decide"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, sends, live>>

Answer ==
    /\ stage = "wire"
    /\ Settle("ok", stamp)
    /\ live' = Append(live, Row(Len(recs) + 1, 0))
    /\ stamp' = 0
    /\ stage' = "ended"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, sends, waiting>>

\* The module hears of the failure and resends on its own after a wait.
DecideOwn ==
    /\ stage = "decide" /\ sends < MaxSends
    /\ planned' = try + 1
    /\ live' = IF ShowAtFailure THEN ShowWaiting(try + 1) ELSE live
    /\ waiting' = IF ShowAtFailure THEN 0 ELSE waiting
    /\ stage' = "wait"
    /\ UNCHANGED <<wireOwn, try, lastOwn, stamp, sends, recs>>

\* The module needs the user: the failed call is final, and shows now.
DecideAsk ==
    /\ stage = "decide"
    /\ planned' = 0
    /\ live' = ShowWaiting(0)
    /\ waiting' = 0
    /\ stage' = "ask"
    /\ UNCHANGED <<wireOwn, try, lastOwn, stamp, sends, recs>>

\* fx sends again inside the try, without the module.
DecideInner ==
    /\ stage = "decide" /\ sends < MaxSends
    /\ live' = IF ShowAtFailure THEN ShowWaiting(0) ELSE live
    /\ waiting' = IF ShowAtFailure THEN 0 ELSE waiting
    /\ stage' = "inner"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, stamp, sends, recs>>

\* The wait ends and the module's own resend goes out as try N.
SendOwn ==
    /\ stage = "wait"
    /\ try' = planned
    /\ lastOwn' = planned
    /\ stamp' = planned
    /\ wireOwn' = TRUE
    /\ planned' = 0
    /\ live' = ShowWaiting(planned)
    /\ waiting' = 0
    /\ sends' = sends + 1
    /\ stage' = "wire"
    /\ UNCHANGED recs

\* The user's answer sends the next try.
SendUser ==
    /\ stage = "ask" /\ sends < MaxSends
    /\ try' = try + 1
    /\ stamp' = 0
    /\ wireOwn' = FALSE
    /\ sends' = sends + 1
    /\ stage' = "wire"
    /\ UNCHANGED <<planned, lastOwn, recs, live, waiting>>

\* fx's own send inside the try: the module made no send for it.
SendInner ==
    /\ stage = "inner"
    /\ stamp' = IF StaleStamp THEN lastOwn ELSE planned
    /\ wireOwn' = FALSE
    /\ live' = ShowWaiting(0)
    /\ waiting' = 0
    /\ sends' = sends + 1
    /\ stage' = "wire"
    /\ UNCHANGED <<try, planned, lastOwn, recs>>

\* Esc while the send is on the wire: its record is cancelled.
CancelOnWire ==
    /\ stage = "wire"
    /\ Settle("cancel", IF UnstampedCancel THEN 0 ELSE stamp)
    /\ live' = Append(live, Row(Len(recs) + 1, 0))
    /\ stamp' = 0
    /\ stage' = "ended"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, sends, waiting>>

\* Esc anywhere else: the step ends, and a failed call still waiting shows
\* as an error.
CancelBetween ==
    /\ stage \in {"decide", "wait", "ask", "inner"}
    /\ live' = ShowWaiting(0)
    /\ waiting' = 0
    /\ stage' = "ended"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, stamp, sends, recs>>

\* fx dies: a resume has what was saved, and the live view is gone.
Crash ==
    /\ Running
    /\ stage' = "crashed"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, stamp, sends, recs, live, waiting>>

Next ==
    \/ Fail \/ Answer
    \/ DecideOwn \/ DecideAsk \/ DecideInner
    \/ SendOwn \/ SendUser \/ SendInner
    \/ CancelOnWire \/ CancelBetween \/ Crash

Spec == Init /\ [][Next]_vars

\* A replay's label for saved record i: the try of the next record when the
\* module resent the request on its own as that send, else none (an error).
ReplayLabel(i) ==
    IF recs[i].o = "fail" /\ i < Len(recs) THEN recs[i + 1].resent ELSE 0

TypeOK ==
    /\ stage \in {"wire", "decide", "wait", "ask", "inner", "ended", "crashed"}
    /\ waiting \in 0..Len(recs)
    /\ \A k \in 1..Len(live) : live[k].i \in 1..Len(recs)

\* Once the request ends, Ctrl+O has shown every record once, in the order
\* they settled.
LiveShowsAll ==
    stage = "ended" =>
        /\ Len(live) = Len(recs)
        /\ \A k \in 1..Len(live) : live[k].i = k

\* A resume names every failed call the way the live view did.
LiveMatchesReplay ==
    stage = "ended" =>
        \A k \in 1..Len(live) : live[k].label = ReplayLabel(live[k].i)

\* Live and after any resume, even one after a crash, "retrying (try N)"
\* names the next send only when it was try N and the module's own.
RetryIsTrue ==
    /\ \A i \in 1..Len(recs) : ReplayLabel(i) # 0 =>
          recs[i + 1].own /\ recs[i + 1].try = ReplayLabel(i)
    /\ \A k \in 1..Len(live) : (live[k].label # 0 /\ live[k].i < Len(recs)) =>
          recs[live[k].i + 1].own /\ recs[live[k].i + 1].try = live[k].label
====
