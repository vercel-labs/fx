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
(* EveryEventDrawn: whenever the loop sleeps long with an event queued, a  *)
(* wake is still to come, so the event never waits for the timeout.        *)
(* OneWakePerArm: each byte spends one arm that an event took, so a loop  *)
(* that runs at its active rate, which never arms, gets no stream of wakes.*)
(*                                                                          *)
(* Mutants: "recheck_before_arm" reads the queues before it arms;          *)
(* "no_recheck" never reads them after the arm; "wake_before_enqueue"      *)
(* wakes before it queues; these lose a wake. "always_wake" writes on      *)
(* every event, armed or not (this change's first form, which woke a       *)
(* running turn's loop thousands of times a second). "no_wake" is fx       *)
(* before this change, whose workers never wake the loop.                  *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS Workers, MaxPushes, Mutant

ASSUME Mutant \in {"none", "recheck_before_arm", "no_recheck", "wake_before_enqueue", "always_wake", "no_wake"}

VARIABLES
    queue,          \* events queued and not yet drained
    armed,          \* the loop's wake is armed
    pipe,           \* a byte waits in the wake pipe
    long,           \* the loop's poll is a long sleep
    wpc,            \* each worker's step in its push
    pending_write,  \* a worker's swap took the arm: its write is due
    lpc,            \* the loop's step
    pushed,         \* events pushed so far
    credit          \* arms that are on or were taken, less the bytes written

vars == <<queue, armed, pipe, long, wpc, pending_write, lpc, pushed, credit>>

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

StartPush(w) ==
    /\ wpc[w] = "idle" /\ pushed < MaxPushes
    /\ pushed' = pushed + 1
    /\ wpc' = [wpc EXCEPT ![w] = PushFirst]
    /\ UNCHANGED <<queue, armed, pipe, long, pending_write, lpc, credit>>

Enqueue(w) ==
    /\ wpc[w] = "enqueue"
    /\ queue' = queue + 1
    /\ wpc' = [wpc EXCEPT ![w] = PushNext("enqueue")]
    /\ UNCHANGED <<armed, pipe, long, pending_write, lpc, pushed, credit>>

\* `armed.swap(false)`: only the swap that found it on owes a write.
Notify(w) ==
    /\ wpc[w] = "notify"
    /\ CASE Mutant = "no_wake" -> UNCHANGED <<armed, pending_write>>
         [] Mutant = "always_wake" -> /\ pending_write' = [pending_write EXCEPT ![w] = TRUE]
                                      /\ UNCHANGED armed
         [] OTHER -> /\ armed' = FALSE
                     /\ pending_write' = [pending_write EXCEPT ![w] = armed]
    /\ wpc' = [wpc EXCEPT ![w] = PushNext("notify")]
    /\ UNCHANGED <<queue, pipe, long, lpc, pushed, credit>>

Write(w) ==
    /\ wpc[w] = "write"
    /\ pipe' = (pipe \/ pending_write[w])
    /\ credit' = IF pending_write[w] /\ credit > -MaxPushes THEN credit - 1 ELSE credit
    /\ pending_write' = [pending_write EXCEPT ![w] = FALSE]
    /\ wpc' = [wpc EXCEPT ![w] = PushNext("write")]
    /\ UNCHANGED <<queue, armed, long, lpc, pushed>>

\* The loop takes every queued event and draws it.
Drain ==
    /\ lpc = "drain"
    /\ queue' = 0
    /\ lpc' = "decide"
    /\ UNCHANGED <<armed, pipe, long, wpc, pending_write, pushed, credit>>

\* The facts pick a short poll at the active rate, or a long sleep.
DecideShort ==
    /\ lpc = "decide"
    /\ long' = FALSE
    /\ lpc' = "poll"
    /\ UNCHANGED <<queue, armed, pipe, wpc, pending_write, pushed, credit>>

DecideLong ==
    /\ lpc = "decide"
    /\ long' = TRUE
    /\ lpc' = IF Mutant = "recheck_before_arm" THEN "recheck" ELSE "arm"
    /\ UNCHANGED <<queue, armed, pipe, wpc, pending_write, pushed, credit>>

Arm ==
    /\ lpc = "arm"
    /\ armed' = TRUE
    \* A new arm adds one credit; arming again while the arm is still on adds
    \* none, since no event took the first.
    /\ credit' = IF armed THEN credit ELSE credit + 1
    /\ lpc' = IF Mutant \in {"recheck_before_arm", "no_recheck"} THEN "poll" ELSE "recheck"
    /\ UNCHANGED <<queue, pipe, long, wpc, pending_write, pushed>>

\* An event found here makes the poll return at once, and the loop disarms.
Recheck ==
    /\ lpc = "recheck"
    /\ IF queue > 0
       THEN /\ long' = FALSE
            /\ armed' = FALSE
            /\ credit' = IF armed THEN credit - 1 ELSE credit
            /\ lpc' = "poll"
       ELSE /\ UNCHANGED <<long, armed, credit>>
            /\ lpc' = IF Mutant = "recheck_before_arm" THEN "arm" ELSE "poll"
    /\ UNCHANGED <<queue, pipe, wpc, pending_write, pushed>>

\* A byte in the pipe wakes the poll, which reads every byte.
WakeByPipe ==
    /\ lpc = "poll" /\ pipe
    /\ pipe' = FALSE
    /\ lpc' = "drain"
    /\ UNCHANGED <<queue, armed, long, wpc, pending_write, pushed, credit>>

\* The poll times out, or a key or a resize wakes it.
WakeOtherwise ==
    /\ lpc = "poll"
    /\ lpc' = "drain"
    /\ UNCHANGED <<queue, armed, pipe, long, wpc, pending_write, pushed, credit>>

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

\* No event waits for the long sleep's timeout when no other wake comes.
EveryEventDrawn == (lpc = "poll" /\ long /\ queue > 0) => WakeComing

\* Each byte spends one arm that an event took, so a running turn, whose
\* loop never arms, gets no stream of wakes.
OneWakePerArm == credit >= 0
=============================================================================
