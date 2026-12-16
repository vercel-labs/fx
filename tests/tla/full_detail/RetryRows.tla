---- MODULE RetryRows ----
\* How Ctrl+O names the failed turn calls of one model request, live and
\* after a resume.
\*
\* The request goes out as try 1. A send fails, answers, or is cancelled. After
\* a failure the recovery module either resends on its own once a wait ends
\* (try N + 1), or needs the user, whose answer sends the next try; or fx
\* sends again inside the same try without the module, as after a
\* compaction. A compaction can also run after the wait and before the
\* module's resend goes out, as a /compact typed in the wait does; its record
\* is no turn call. Esc can end the request at any point, and fx can die at
\* any point.
\*
\* The rule: a failed call says "retrying (try N)" when the request's next
\* send is try N and the module made it on its own; any other failed call is
\* an error. fx saves a failed call before the module decides, and the
\* session log never rewrites a record. So the write right before the
\* module's own resend keeps N beside the module's record (an `own_resend`
\* item), the resend's first record keeps it too, and a replay reads the
\* label from the item, or else from the next turn call's record
\* (`session_log.zig` noteOwnResend, `full_transcript_metadata.savedNextTry`).
\* Live, the failed call waits until that write lands, or until the module
\* says it sends nothing on its own, and then shows; a record that settles
\* while it waits, such as a compaction's, shows after it (`orchestrator.zig`
\* `CallRows`). A record of any other outcome shows at once.
\*
\* Planted bugs, one constant each:
\*   ShowAtFailure     the live row shows the module's plan when it decides,
\*                     so Esc in the wait leaves "retrying" live and an
\*                     error in a replay (fx before #3571)
\*   StaleStamp        a send fx makes inside a try keeps the try of the
\*                     module's last own resend (fx before #3571)
\*   UnstampedCancel   a send cancelled on the wire saves no try (fx before
\*                     #3571); its config also leaves out the item, which
\*                     covers it otherwise
\*   NoSendItem        the write before the module's own resend keeps no
\*                     try, so fx killed with it on the wire leaves an error
\*                     after a resume (#3571)
\*   ShowBeforeSave    the failed call shows before that write lands
\*   PeekAtCompaction  a compaction's record shows the failed call first,
\*                     with the module's plan, so Esc in the compaction
\*                     leaves "retrying" live and an error in a replay (#3571)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS MaxSends, MaxCompacts, ShowAtFailure, StaleStamp, UnstampedCancel,
          NoSendItem, ShowBeforeSave, PeekAtCompaction

ASSUME MaxSends \in Nat \ {0} /\ MaxCompacts \in Nat
ASSUME \A flag \in {ShowAtFailure, StaleStamp, UnstampedCancel, NoSendItem, ShowBeforeSave, PeekAtCompaction} :
          flag \in BOOLEAN

VARIABLES
    stage,      \* "wire", "decide", "wait", "preflight", "saved", "ask",
                \* "inner", "ended", "crashed"
    try,        \* the module's try number of the latest send
    planned,    \* the module's own resend no send has taken yet, or 0
    lastOwn,    \* the try of the module's last own resend, for StaleStamp
    stamp,      \* the try the send on the wire gives its first record, or 0
    wireOwn,    \* the send on the wire is the module's own resend
    sends,      \* sends so far
    lastFail,   \* index of the newest failed record, or 0
    recs,       \* saved records in order: [o, resent, try, own], where o
                \* is "fail", "ok", "cancel" or "compact"
    items,      \* saved own_resend items in order: [after, try], after the
                \* number of records saved before it
    sent,       \* the module's own resends that went out: [i, try], i the
                \* failed record they sent again
    live,       \* rows Ctrl+O showed, in order: [i, label]
    waiting,    \* index of a failed record not shown yet, or 0
    later,      \* records that settled while it waits, to show after it
    compacts    \* compactions so far

vars == <<stage, try, planned, lastOwn, stamp, wireOwn, sends, lastFail, recs, items, sent, live, waiting, later, compacts>>

Init ==
    /\ stage = "wire"
    /\ try = 1
    /\ planned = 0
    /\ lastOwn = 0
    /\ stamp = 0
    /\ wireOwn = FALSE
    /\ sends = 1
    /\ lastFail = 0
    /\ recs = <<>>
    /\ items = <<>>
    /\ sent = {}
    /\ live = <<>>
    /\ waiting = 0
    /\ later = <<>>
    /\ compacts = 0

Running == stage \notin {"ended", "crashed"}

Row(i, label) == [i |-> i, label |-> label]

\* The waiting failed call shows with `label`, then the records behind it;
\* nothing when none waits.
Flush(label) ==
    /\ live' = IF waiting = 0 THEN live
               ELSE Append(live, Row(waiting, label)) \o [k \in 1..Len(later) |-> Row(later[k], 0)]
    /\ waiting' = 0
    /\ later' = <<>>

\* The send on the wire settles with a record of outcome `o`.
Settle(o, resent) ==
    recs' = Append(recs, [o |-> o, resent |-> resent, try |-> try, own |-> wireOwn])

Fail ==
    /\ stage = "wire"
    /\ Settle("fail", stamp)
    /\ stamp' = 0
    /\ lastFail' = Len(recs) + 1
    /\ waiting' = Len(recs) + 1
    /\ stage' = "decide"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, sends, items, sent, live, later, compacts>>

Answer ==
    /\ stage = "wire"
    /\ Settle("ok", stamp)
    /\ live' = Append(live, Row(Len(recs) + 1, 0))
    /\ stamp' = 0
    /\ stage' = "ended"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, sends, lastFail, items, sent, waiting, later, compacts>>

\* The module hears of the failure and resends on its own after a wait.
DecideOwn ==
    /\ stage = "decide" /\ sends < MaxSends
    /\ planned' = try + 1
    /\ IF ShowAtFailure THEN Flush(try + 1) ELSE UNCHANGED <<live, waiting, later>>
    /\ stage' = "wait"
    /\ UNCHANGED <<wireOwn, try, lastOwn, stamp, sends, lastFail, recs, items, sent, compacts>>

\* The module needs the user: the failed call is final, and shows now.
DecideAsk ==
    /\ stage = "decide"
    /\ planned' = 0
    /\ Flush(0)
    /\ stage' = "ask"
    /\ UNCHANGED <<wireOwn, try, lastOwn, stamp, sends, lastFail, recs, items, sent, compacts>>

\* fx sends again inside the try, without the module.
DecideInner ==
    /\ stage = "decide" /\ sends < MaxSends
    /\ IF ShowAtFailure THEN Flush(0) ELSE UNCHANGED <<live, waiting, later>>
    /\ stage' = "inner"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, stamp, sends, lastFail, recs, items, sent, compacts>>

\* The wait ends: the module's resend is next, once its request is built.
WaitEnds ==
    /\ stage = "wait"
    /\ stage' = "preflight"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, stamp, sends, lastFail, recs, items, sent, live, waiting, later, compacts>>

\* A compaction runs before the next send goes out and settles with a
\* record of its own. With PeekAtCompaction, the failed call shows first,
\* with the module's plan.
Compact ==
    /\ stage \in {"preflight", "inner"} /\ compacts < MaxCompacts
    /\ recs' = Append(recs, [o |-> "compact", resent |-> 0, try |-> try, own |-> FALSE])
    /\ compacts' = compacts + 1
    /\ IF waiting = 0
          THEN /\ live' = Append(live, Row(Len(recs) + 1, 0))
               /\ UNCHANGED <<waiting, later>>
       ELSE IF PeekAtCompaction
          THEN /\ live' = Append(live, Row(waiting, IF stage = "preflight" THEN planned ELSE 0))
                          \o [k \in 1..Len(later) |-> Row(later[k], 0)] \o <<Row(Len(recs) + 1, 0)>>
               /\ waiting' = 0
               /\ later' = <<>>
          ELSE /\ later' = Append(later, Len(recs) + 1)
               /\ UNCHANGED <<live, waiting>>
    /\ UNCHANGED <<stage, try, planned, lastOwn, stamp, wireOwn, sends, lastFail, items, sent>>

\* The item the write before the module's own resend keeps.
OwnItem == IF NoSendItem THEN items ELSE Append(items, [after |-> Len(recs), try |-> planned])

\* The write before the module's own resend lands with its try, and the
\* failed call shows after it. With ShowBeforeSave, it shows first and the
\* write lands in SendOwn.
SaveOwn ==
    /\ stage = "preflight"
    /\ items' = IF ShowBeforeSave THEN items ELSE OwnItem
    /\ Flush(planned)
    /\ sent' = sent \cup {[i |-> lastFail, try |-> planned]}
    /\ stage' = "saved"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, stamp, sends, lastFail, recs, compacts>>

\* The module's own resend goes out as try N.
SendOwn ==
    /\ stage = "saved"
    /\ items' = IF ShowBeforeSave THEN OwnItem ELSE items
    /\ try' = planned
    /\ lastOwn' = planned
    /\ stamp' = planned
    /\ wireOwn' = TRUE
    /\ planned' = 0
    /\ sends' = sends + 1
    /\ stage' = "wire"
    /\ UNCHANGED <<lastFail, recs, sent, live, waiting, later, compacts>>

\* The user's answer sends the next try.
SendUser ==
    /\ stage = "ask" /\ sends < MaxSends
    /\ try' = try + 1
    /\ stamp' = 0
    /\ wireOwn' = FALSE
    /\ sends' = sends + 1
    /\ stage' = "wire"
    /\ UNCHANGED <<planned, lastOwn, lastFail, recs, items, sent, live, waiting, later, compacts>>

\* fx's own send inside the try: the module made no send for it.
SendInner ==
    /\ stage = "inner"
    /\ stamp' = IF StaleStamp THEN lastOwn ELSE planned
    /\ wireOwn' = FALSE
    /\ Flush(0)
    /\ sends' = sends + 1
    /\ stage' = "wire"
    /\ UNCHANGED <<try, planned, lastOwn, lastFail, recs, items, sent, compacts>>

\* Esc while the send is on the wire: its record is cancelled.
CancelOnWire ==
    /\ stage = "wire"
    /\ Settle("cancel", IF UnstampedCancel THEN 0 ELSE stamp)
    /\ live' = Append(live, Row(Len(recs) + 1, 0))
    /\ stamp' = 0
    /\ stage' = "ended"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, sends, lastFail, items, sent, waiting, later, compacts>>

\* Esc anywhere else before a send: the step ends, and a failed call still
\* waiting shows as an error. After the write before a send, that send
\* goes out and its record settles, cancelled at worst (CancelOnWire).
CancelBetween ==
    /\ stage \in {"decide", "wait", "preflight", "ask", "inner"}
    /\ Flush(0)
    /\ stage' = "ended"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, stamp, sends, lastFail, recs, items, sent, compacts>>

\* fx dies: a resume has what was saved, and the live view is gone.
Crash ==
    /\ Running
    /\ stage' = "crashed"
    /\ UNCHANGED <<wireOwn, try, planned, lastOwn, stamp, sends, lastFail, recs, items, sent, live, waiting, later, compacts>>

Next ==
    \/ Fail \/ Answer
    \/ DecideOwn \/ DecideAsk \/ DecideInner
    \/ WaitEnds \/ Compact \/ SaveOwn \/ SendOwn \/ SendUser \/ SendInner
    \/ CancelOnWire \/ CancelBetween \/ Crash

Spec == Init /\ [][Next]_vars

Min(set) == CHOOSE m \in set : \A other \in set : m <= other
Max(set) == CHOOSE m \in set : \A other \in set : m >= other

TurnCall(j) == recs[j].o # "compact"

\* The next turn call after record i, or 0.
NextTurn(i) ==
    LET after == {j \in (i + 1)..Len(recs) : TurnCall(j)}
    IN IF after = {} THEN 0 ELSE Min(after)

\* The newest turn call among the first n records, or 0.
NewestTurn(n) ==
    LET upto == {j \in 1..n : TurnCall(j)}
    IN IF upto = {} THEN 0 ELSE Max(upto)

\* A replay's label for saved record i: for a failed call, the try of the
\* first item saved while it was the newest turn call, or else the try the
\* next turn call's record keeps; none, an error, for every other record.
ReplayLabel(i) ==
    LET mine == {k \in 1..Len(items) : NewestTurn(items[k].after) = i}
    IN IF recs[i].o # "fail" THEN 0
       ELSE IF mine # {} THEN items[Min(mine)].try
       ELSE IF NextTurn(i) # 0 THEN recs[NextTurn(i)].resent
       ELSE 0

TypeOK ==
    /\ stage \in {"wire", "decide", "wait", "preflight", "saved", "ask", "inner", "ended", "crashed"}
    /\ waiting \in 0..Len(recs)
    /\ \A k \in 1..Len(live) : live[k].i \in 1..Len(recs)
    /\ \A k \in 1..Len(later) : later[k] \in 1..Len(recs)

\* Records wait only behind a failed call that waits.
LaterOnlyBehind == waiting = 0 => later = <<>>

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

\* fx can die at any point, and a resume still names every row the live
\* view showed the way it did.
CrashKeepsLive ==
    stage = "crashed" =>
        \A k \in 1..Len(live) : live[k].label = ReplayLabel(live[k].i)

\* After any resume, and live once the request is over, "retrying (try N)"
\* names a failed call only when the module sent its request again on its
\* own as try N.
RetryIsTrue ==
    /\ \A i \in 1..Len(recs) : ReplayLabel(i) # 0 => [i |-> i, try |-> ReplayLabel(i)] \in sent
    /\ ~Running =>
          \A k \in 1..Len(live) : live[k].label # 0 => [i |-> live[k].i, try |-> live[k].label] \in sent
====
