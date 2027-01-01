------------------------------ MODULE LoopWake ------------------------------
(***************************************************************************)
(* How a worker's event wakes the app's event loop                          *)
(* (`src/core/agent/loop_wake.zig`; the worker's event queue calls `notify` *)
(* after each event it adds, `src/core/agent/event_queue.zig` on_push, and  *)
(* the loop arms in `src/main.zig` `armedPollTimeout`).                    *)
(*                                                                          *)
(* Each pass the loop drains the queues, then picks its poll: a short one  *)
(* at the active rate, whose next pass drains again anyway, or a long      *)
(* sleep. Before a long sleep it arms the wake, then reads the queues once *)
(* more: an event found there makes the poll return at once. A worker      *)
(* queues its event, then swaps the arm off; only the swap that found it   *)
(* on writes one byte to the loop's wake pipe. A poll sleeps until a byte, *)
(* a timeout, or another wake such as a key.                               *)
(*                                                                          *)
(* A permission request queues no event: it sets its worker's mark, then  *)
(* swaps the arm off as an event does (`WorkerRuntime.requestPermissionWhen`).*)
(* The read after the arm takes every mark and returns at once for one; a   *)
(* pass draws the approval, and only that read clears the mark.            *)
(*                                                                          *)
(* EveryEventDrawn: whenever the loop sleeps long with an event queued or  *)
(* an approval not drawn, a wake is still to come, so neither waits for    *)
(* the timeout.                                                             *)
(* OneWakePerArm: each byte spends one arm that an event took, so a loop  *)
(* that runs at its active rate, which never arms, gets no stream of wakes.*)
(*                                                                          *)
(* The `/resume` picker's first page (S4.10, D124) is one more event: its *)
(* worker (PageWorker) pushes it once and notifies. While it is still to   *)
(* come or not yet drawn, the loop arms before every poll, short ones too, *)
(* so the page never waits for a poll's timeout (PageNeverWaits); the loop *)
(* knows a page is coming, as it cannot know of a turn's next event.      *)
(*                                                                          *)
(* Mutants: "recheck_before_arm" reads the queues before it arms;          *)
(* "no_recheck" never reads them after the arm; "wake_before_enqueue"      *)
(* wakes before it queues; these lose a wake. "always_wake" writes on      *)
(* every event, armed or not (this change's first form, which woke a       *)
(* running turn's loop thousands of times a second). "no_wake" is fx       *)
(* before the wake, whose workers never wake the loop. "approval_today"   *)
(* is fx before the mark, whose permission request neither marks nor       *)
(* wakes; "approval_no_mark" wakes but sets no mark, and                   *)
(* "approval_no_wake" marks but never wakes: each loses a wake.            *)
(* "page_short_no_arm" polls short without arming while a page is coming, *)
(* as fx did when it polled for the page.                                  *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS Workers, MaxPushes, Mutant, PageWorker

ASSUME Mutant \in {"none", "recheck_before_arm", "no_recheck", "wake_before_enqueue", "always_wake", "no_wake",
                   "approval_today", "approval_no_mark", "approval_no_wake", "page_short_no_arm"}
ASSUME PageWorker \in Workers \cup {"none"}

Kinds == {"event", "approval"}

ApprovalMarks == Mutant \notin {"approval_today", "approval_no_mark"}
ApprovalWakes == Mutant \notin {"approval_today", "approval_no_wake"}

VARIABLES
    queue,          \* events queued and not yet drained
    armed,          \* the loop's wake is armed
    pipe,           \* a byte waits in the wake pipe
    long,           \* the loop's poll is a long sleep
    wpc,            \* each worker's step in its push
    pending_write,  \* a worker's swap took the arm: its write is due
    lpc,            \* the loop's step
    pushed,         \* events pushed so far
    credit,         \* arms that are on or were taken, less the bytes written
    wkind,          \* what each worker pushes: an event or a permission request
    posted,         \* a permission request's mark that no read after an arm took
    unseen,         \* a permission request that no pass has drawn
    page_pushed,    \* the page worker started its one push
    page_queued,    \* the page is queued and not yet drawn
    waits           \* the poll waits for a wake or its timeout, short or long

vars == <<queue, armed, pipe, long, wpc, pending_write, lpc, pushed, credit, wkind, posted, unseen,
          page_pushed, page_queued, waits>>

\* The loop's `firstPagePending`: the page is still to come, or not yet drawn.
PageExpected ==
    PageWorker # "none" /\ (~page_pushed \/ wpc[PageWorker] = "enqueue" \/ page_queued)

PushFirst == IF Mutant = "wake_before_enqueue" THEN "notify" ELSE "enqueue"
PushNext(step) ==
    IF Mutant = "wake_before_enqueue"
    THEN CASE step = "notify" -> "write" [] step = "write" -> "enqueue" [] step = "enqueue" -> "idle"
    ELSE CASE step = "enqueue" -> "notify" [] step = "notify" -> "write" [] step = "write" -> "idle"

TypeOK ==
    /\ queue \in 0..MaxPushes
    /\ armed \in BOOLEAN
    /\ pipe \in BOOLEAN
    /\ long \in BOOLEAN
    /\ wpc \in [Workers -> {"idle", "enqueue", "notify", "write"}]
    /\ pending_write \in [Workers -> BOOLEAN]
    /\ lpc \in {"drain", "decide", "arm", "recheck", "poll"}
    /\ pushed \in 0..MaxPushes
    /\ credit \in -MaxPushes..(Cardinality(Workers) + 1)
    /\ wkind \in [Workers -> Kinds]
    /\ posted \in BOOLEAN
    /\ unseen \in BOOLEAN
    /\ page_pushed \in BOOLEAN
    /\ page_queued \in BOOLEAN
    /\ waits \in BOOLEAN

Init ==
    /\ queue = 0
    /\ armed = FALSE
    /\ pipe = FALSE
    /\ long = FALSE
    /\ wpc = [w \in Workers |-> "idle"]
    /\ pending_write = [w \in Workers |-> FALSE]
    /\ lpc = "drain"
    /\ pushed = 0
    /\ credit = 0
    /\ wkind = [w \in Workers |-> "event"]
    /\ posted = FALSE
    /\ unseen = FALSE
    /\ page_pushed = FALSE
    /\ page_queued = FALSE
    /\ waits = FALSE

StartPush(w) ==
    /\ wpc[w] = "idle" /\ pushed < MaxPushes
    \* The page worker reads one page, and a page is an event.
    /\ w = PageWorker => ~page_pushed
    /\ pushed' = pushed + 1
    /\ IF w = PageWorker
       THEN wkind' = [wkind EXCEPT ![w] = "event"]
       ELSE \E k \in Kinds : wkind' = [wkind EXCEPT ![w] = k]
    /\ wpc' = [wpc EXCEPT ![w] = PushFirst]
    /\ page_pushed' = (page_pushed \/ w = PageWorker)
    /\ UNCHANGED <<queue, armed, pipe, long, pending_write, lpc, credit, posted, unseen, page_queued, waits>>

\* An event joins the queue; a permission request registers and sets its mark.
Enqueue(w) ==
    /\ wpc[w] = "enqueue"
    /\ IF wkind[w] = "event"
       THEN /\ queue' = queue + 1
            /\ UNCHANGED <<posted, unseen>>
       ELSE /\ unseen' = TRUE
            /\ posted' = (posted \/ ApprovalMarks)
            /\ UNCHANGED queue
    /\ page_queued' = (page_queued \/ w = PageWorker)
    /\ wpc' = [wpc EXCEPT ![w] = PushNext("enqueue")]
    /\ UNCHANGED <<armed, pipe, long, pending_write, lpc, pushed, credit, wkind, page_pushed, waits>>

\* `armed.swap(false)`: only the swap that found it on owes a write.
Notify(w) ==
    /\ wpc[w] = "notify"
    /\ CASE Mutant = "no_wake" -> UNCHANGED <<armed, pending_write>>
         [] wkind[w] = "approval" /\ ~ApprovalWakes -> UNCHANGED <<armed, pending_write>>
         [] Mutant = "always_wake" -> /\ pending_write' = [pending_write EXCEPT ![w] = TRUE]
                                      /\ UNCHANGED armed
         [] OTHER -> /\ armed' = FALSE
                     /\ pending_write' = [pending_write EXCEPT ![w] = armed]
    /\ wpc' = [wpc EXCEPT ![w] = PushNext("notify")]
    /\ UNCHANGED <<queue, pipe, long, lpc, pushed, credit, wkind, posted, unseen, page_pushed, page_queued, waits>>

Write(w) ==
    /\ wpc[w] = "write"
    /\ pipe' = (pipe \/ pending_write[w])
    /\ credit' = IF pending_write[w] /\ credit > -MaxPushes THEN credit - 1 ELSE credit
    /\ pending_write' = [pending_write EXCEPT ![w] = FALSE]
    /\ wpc' = [wpc EXCEPT ![w] = PushNext("write")]
    /\ UNCHANGED <<queue, armed, long, lpc, pushed, wkind, posted, unseen, page_pushed, page_queued, waits>>

\* The loop takes every queued event and draws it, and draws every approval
\* its workers wait on. It leaves the marks to the read after an arm.
Drain ==
    /\ lpc = "drain"
    /\ queue' = 0
    /\ unseen' = FALSE
    /\ page_queued' = FALSE
    /\ lpc' = "decide"
    /\ UNCHANGED <<armed, pipe, long, wpc, pending_write, pushed, credit, wkind, posted, page_pushed, waits>>

\* The facts pick a short poll at the active rate, or a long sleep. A short
\* poll arms too while the picker's page is expected.
DecideShort ==
    /\ lpc = "decide"
    /\ long' = FALSE
    /\ lpc' = IF PageExpected /\ Mutant # "page_short_no_arm" THEN "arm" ELSE "poll"
    /\ waits' = TRUE
    /\ UNCHANGED <<queue, armed, pipe, wpc, pending_write, pushed, credit, wkind, posted, unseen, page_pushed, page_queued>>

DecideLong ==
    /\ lpc = "decide"
    /\ long' = TRUE
    /\ lpc' = IF Mutant = "recheck_before_arm" THEN "recheck" ELSE "arm"
    /\ waits' = TRUE
    /\ UNCHANGED <<queue, armed, pipe, wpc, pending_write, pushed, credit, wkind, posted, unseen, page_pushed, page_queued>>

Arm ==
    /\ lpc = "arm"
    /\ armed' = TRUE
    \* A new arm adds one credit; arming again while the arm is still on adds
    \* none, since no event took the first.
    /\ credit' = IF armed THEN credit ELSE credit + 1
    /\ lpc' = IF Mutant \in {"recheck_before_arm", "no_recheck"} THEN "poll" ELSE "recheck"
    /\ UNCHANGED <<queue, pipe, long, wpc, pending_write, pushed, wkind, posted, unseen, page_pushed, page_queued, waits>>

\* An event or a mark found here makes the poll return at once, and the loop
\* disarms. The read takes every mark.
Recheck ==
    /\ lpc = "recheck"
    /\ posted' = FALSE
    /\ IF queue > 0 \/ posted
       THEN /\ long' = FALSE
            /\ waits' = FALSE
            /\ armed' = FALSE
            /\ credit' = IF armed THEN credit - 1 ELSE credit
            /\ lpc' = "poll"
       ELSE /\ UNCHANGED <<long, armed, credit, waits>>
            /\ lpc' = IF Mutant = "recheck_before_arm" THEN "arm" ELSE "poll"
    /\ UNCHANGED <<queue, pipe, wpc, pending_write, pushed, wkind, unseen, page_pushed, page_queued>>

\* A byte in the pipe wakes the poll, which reads every byte.
WakeByPipe ==
    /\ lpc = "poll" /\ pipe
    /\ pipe' = FALSE
    /\ lpc' = "drain"
    /\ UNCHANGED <<queue, armed, long, wpc, pending_write, pushed, credit, wkind, posted, unseen, page_pushed, page_queued, waits>>

\* The poll times out, or a key or a resize wakes it.
WakeOtherwise ==
    /\ lpc = "poll"
    /\ lpc' = "drain"
    /\ UNCHANGED <<queue, armed, pipe, long, wpc, pending_write, pushed, credit, wkind, posted, unseen, page_pushed, page_queued, waits>>

Next ==
    \/ \E w \in Workers : StartPush(w) \/ Enqueue(w) \/ Notify(w) \/ Write(w)
    \/ Drain \/ DecideShort \/ DecideLong \/ Arm \/ Recheck \/ WakeByPipe \/ WakeOtherwise

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* A wake still to come: a byte in the pipe, a write that is due, or a worker
\* about to take an arm that is on.
WakeComing ==
    \/ pipe
    \/ \E w \in Workers : pending_write[w]
    \/ (armed /\ \E w \in Workers : wpc[w] = "notify")

\* No event and no approval waits for the long sleep's timeout when no other
\* wake comes.
EveryEventDrawn == (lpc = "poll" /\ long /\ (queue > 0 \/ unseen)) => WakeComing

\* A queued picker page never waits for a poll's timeout, short or long.
PageNeverWaits == (lpc = "poll" /\ waits /\ page_queued) => WakeComing

\* Each byte spends one arm that an event took, so a running turn, whose
\* loop never arms, gets no stream of wakes.
OneWakePerArm == credit >= 0
=============================================================================
