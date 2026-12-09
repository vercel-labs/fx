------------------------------ MODULE LoopWake ------------------------------
(***************************************************************************)
(* How a worker's event wakes the app's event loop                          *)
(* (`src/core/agent/loop_wake.zig`, called from `src/core/agent/            *)
(* worker_runtime.zig` after each event it queues, and cleared by the loop  *)
(* in `src/main.zig` `loopCollectFacts` before it reads any queue).          *)
(*                                                                          *)
(* A worker queues an event, then swaps the `owed` flag to true; only the   *)
(* swap that found it false writes one byte to the loop's wake pipe. The   *)
(* loop clears the flag, reads (drains) the queues, and polls the pipe. A  *)
(* poll with no byte sleeps until a timeout or another wake, such as a     *)
(* key. The flag keeps a burst of events to one write each loop pass.      *)
(*                                                                          *)
(* EveryEventDrawn: whenever the loop polls with an event in the queue, a   *)
(* wake is still to come, so the event never waits for a timeout.           *)
(* Mutants: "clear_after_drain" clears the flag after the drain, so a push *)
(* between the drain and the clear finds the flag set and writes nothing;  *)
(* "wake_before_enqueue" swaps and writes before it queues; "no_wake" is   *)
(* fx before this change, whose workers never wake the loop.               *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Workers, MaxPushes, Mutant

ASSUME Mutant \in {"none", "clear_after_drain", "wake_before_enqueue", "no_wake"}

VARIABLES
    queue,          \* events queued and not yet drained
    owed,           \* the flag: a wake is owed since the loop last cleared
    pipe,           \* a byte waits in the wake pipe
    wpc,            \* each worker's step in its push
    pending_write,  \* a worker's swap found the flag false: its write is due
    lpc,            \* the loop's step
    pushed          \* events pushed so far

vars == <<queue, owed, pipe, wpc, pending_write, lpc, pushed>>

\* The loop's order of steps in one pass.
LoopNext(step) ==
    IF Mutant = "clear_after_drain"
    THEN CASE step = "drain" -> "clear" [] step = "clear" -> "poll" [] step = "poll" -> "drain"
    ELSE CASE step = "clear" -> "drain" [] step = "drain" -> "poll" [] step = "poll" -> "clear"
LoopFirst == IF Mutant = "clear_after_drain" THEN "drain" ELSE "clear"

\* A worker's order of steps in one push.
PushFirst == IF Mutant = "wake_before_enqueue" THEN "swap" ELSE "enqueue"
PushNext(step) ==
    IF Mutant = "wake_before_enqueue"
    THEN CASE step = "swap" -> "write" [] step = "write" -> "enqueue" [] step = "enqueue" -> "idle"
    ELSE CASE step = "enqueue" -> "swap" [] step = "swap" -> "write" [] step = "write" -> "idle"

TypeOK ==
    /\ queue \in 0..MaxPushes
    /\ owed \in BOOLEAN
    /\ pipe \in BOOLEAN
    /\ wpc \in [Workers -> {"idle", "enqueue", "swap", "write"}]
    /\ pending_write \in [Workers -> BOOLEAN]
    /\ lpc \in {"clear", "drain", "poll"}
    /\ pushed \in 0..MaxPushes

Init ==
    /\ queue = 0
    /\ owed = FALSE
    /\ pipe = FALSE
    /\ wpc = [w \in Workers |-> "idle"]
    /\ pending_write = [w \in Workers |-> FALSE]
    /\ lpc = LoopFirst
    /\ pushed = 0

StartPush(w) ==
    /\ wpc[w] = "idle" /\ pushed < MaxPushes
    /\ pushed' = pushed + 1
    /\ wpc' = [wpc EXCEPT ![w] = PushFirst]
    /\ UNCHANGED <<queue, owed, pipe, pending_write, lpc>>

Enqueue(w) ==
    /\ wpc[w] = "enqueue"
    /\ queue' = queue + 1
    /\ wpc' = [wpc EXCEPT ![w] = PushNext("enqueue")]
    /\ UNCHANGED <<owed, pipe, pending_write, lpc, pushed>>

\* `owed.swap(true)`: only the swap that found it false owes a write.
Swap(w) ==
    /\ wpc[w] = "swap"
    /\ IF Mutant = "no_wake"
       THEN UNCHANGED <<owed, pending_write>>
       ELSE /\ owed' = TRUE
            /\ pending_write' = [pending_write EXCEPT ![w] = ~owed]
    /\ wpc' = [wpc EXCEPT ![w] = PushNext("swap")]
    /\ UNCHANGED <<queue, pipe, lpc, pushed>>

Write(w) ==
    /\ wpc[w] = "write"
    /\ pipe' = (pipe \/ pending_write[w])
    /\ pending_write' = [pending_write EXCEPT ![w] = FALSE]
    /\ wpc' = [wpc EXCEPT ![w] = PushNext("write")]
    /\ UNCHANGED <<queue, owed, lpc, pushed>>

Clear ==
    /\ lpc = "clear"
    /\ owed' = FALSE
    /\ lpc' = LoopNext("clear")
    /\ UNCHANGED <<queue, pipe, wpc, pending_write, pushed>>

\* The loop takes every queued event and draws it.
Drain ==
    /\ lpc = "drain"
    /\ queue' = 0
    /\ lpc' = LoopNext("drain")
    /\ UNCHANGED <<owed, pipe, wpc, pending_write, pushed>>

\* A byte in the pipe wakes the poll, which reads every byte.
WakeByPipe ==
    /\ lpc = "poll" /\ pipe
    /\ pipe' = FALSE
    /\ lpc' = LoopNext("poll")
    /\ UNCHANGED <<queue, owed, wpc, pending_write, pushed>>

\* The poll times out (the idle safety poll), or a key or a resize wakes it.
WakeOtherwise ==
    /\ lpc = "poll"
    /\ lpc' = LoopNext("poll")
    /\ UNCHANGED <<queue, owed, pipe, wpc, pending_write, pushed>>

Next ==
    \/ \E w \in Workers : StartPush(w) \/ Enqueue(w) \/ Swap(w) \/ Write(w)
    \/ Clear \/ Drain \/ WakeByPipe \/ WakeOtherwise

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* A wake still to come: a byte in the pipe, a write that is due, or a worker
\* about to swap a flag that is clear.
WakeComing ==
    \/ pipe
    \/ \E w \in Workers : pending_write[w]
    \/ (~owed /\ \E w \in Workers : wpc[w] = "swap")

\* No event waits for a timeout when no other wake comes.
EveryEventDrawn == (lpc = "poll" /\ queue > 0) => WakeComing
=============================================================================
