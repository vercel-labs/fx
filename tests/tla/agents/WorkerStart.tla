---------------------------- MODULE WorkerStart ----------------------------
(***************************************************************************)
(* When a chat's worker thread starts, and when it is joined (FXC-4422).   *)
(*                                                                         *)
(* Each chat of the terminal app, the first one and each one `/launch` or  *)
(* `--instances` opens, runs its turns on its own worker thread           *)
(* (`Agent.worker_thread`, `src/core/agents/agent.zig`). The main loop     *)
(* admits its work: a prompt the person types, a `/compact`, a turn a      *)
(* resume continues, and a subagent's report (`App.postAgentMessage`). All *)
(* of them run on the main loop, which also closes a chat (`/close`: the   *)
(* worker is asked to stop and joined in one call) and ends fx (every      *)
(* worker asked to stop, then each joined until a deadline). The worker    *)
(* thread takes work, runs it, and ends once it is asked to stop.          *)
(*                                                                         *)
(* A closed chat can stay listed until its subagent slot thread lets go,   *)
(* and the main loop can still offer it work then; its stopped worker      *)
(* refuses the work. A subagent's thread starts when its run is admitted,  *)
(* before its work is queued (`ensureChild`); the model leaves it out.     *)
(*                                                                         *)
(* fx before FXC-4422 started the thread when the chat opened              *)
(* (Start = "launch"), so 1,000 idle chats held 1,000 threads, each with   *)
(* its stack and its thread-local signal stack resident. The design        *)
(* starts it in the admission that offers the chat its first work, before  *)
(* that admission queues anything (Start = "admit", StartFirst), and never *)
(* for a worker that was asked to stop (StopGuard). Start = "sweep" is the *)
(* other design: admissions only queue, and a main loop pass starts the    *)
(* thread of each chat whose queue holds work.                             *)
(*                                                                         *)
(* Rules:                                                                  *)
(*   IdleHoldsNoThread  a chat that nobody offered work holds no thread;   *)
(*   NoStrandedWork     queued work that its worker may still run always   *)
(*                      has a running thread to run it;                    *)
(*   JoinedWhenClosed   a closed chat holds no thread that was not joined; *)
(*   WorkRuns           queued work runs, unless its worker was asked to   *)
(*                      stop (with the worker's actions fair).             *)
(*                                                                         *)
(* A thread start can fail (SpawnFails), as `std.Thread.spawn` can when    *)
(* the system is out of threads or memory. In the design the admission     *)
(* then fails before it queues, so the person sees an error and nothing    *)
(* waits for a thread that never comes.                                    *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Chats,       \* the chats a run can open
  First,       \* the chat fx opens at startup
  MaxWork,     \* the most work a chat's queue holds in the model
  Start,       \* "launch", "admit", or "sweep", as above
  StartFirst,  \* TRUE: an admission starts the thread before it queues
  StopGuard,   \* TRUE: no thread starts for a worker asked to stop
  MailStarts,  \* TRUE: a subagent's report starts the thread as a prompt does
  SpawnFails   \* TRUE: a thread start may fail

ASSUME First \in Chats
ASSUME Start \in {"launch", "admit", "sweep"}
ASSUME {StartFirst, StopGuard, MailStarts, SpawnFails} \subseteq BOOLEAN

ThreadStates == {"none", "running", "ended", "joined"}
Kinds == {"typed", "mail"}

VARIABLES
  opened,   \* [Chats -> BOOLEAN] the chat was opened in this run
  open,     \* [Chats -> BOOLEAN] the chat is open
  thread,   \* [Chats -> ThreadStates] its worker thread
  stop,     \* [Chats -> BOOLEAN] its worker was asked to stop
  queue,    \* [Chats -> 0..MaxWork] work queued for its worker
  busy,     \* [Chats -> BOOLEAN] its worker runs a piece of work
  offered,  \* [Chats -> BOOLEAN] the main loop offered it work
  main,     \* "loop", "closing", "exiting", or "ended"
  closing   \* the chat a close is joining, or First while none is

vars == <<opened, open, thread, stop, queue, busy, offered, main, closing>>

LaunchThread == IF Start = "launch" THEN "running" ELSE "none"

TypeOK ==
  /\ opened \in [Chats -> BOOLEAN]
  /\ open \in [Chats -> BOOLEAN]
  /\ thread \in [Chats -> ThreadStates]
  /\ stop \in [Chats -> BOOLEAN]
  /\ queue \in [Chats -> 0..MaxWork]
  /\ busy \in [Chats -> BOOLEAN]
  /\ offered \in [Chats -> BOOLEAN]
  /\ main \in {"loop", "closing", "exiting", "ended"}
  /\ closing \in Chats

Init ==
  /\ opened = [c \in Chats |-> c = First]
  /\ open = [c \in Chats |-> c = First]
  /\ thread = [c \in Chats |-> IF c = First THEN LaunchThread ELSE "none"]
  /\ stop = [c \in Chats |-> FALSE]
  /\ queue = [c \in Chats |-> 0]
  /\ busy = [c \in Chats |-> FALSE]
  /\ offered = [c \in Chats |-> FALSE]
  /\ main = "loop"
  /\ closing = First

-----------------------------------------------------------------------------
(* The main loop. *)

(* `/launch` or `--instances` opens chat c. A screen id is never reused, so *)
(* a chat opens once.                                                       *)
Launch(c) ==
  /\ main = "loop"
  /\ ~opened[c]
  /\ opened' = [opened EXCEPT ![c] = TRUE]
  /\ open' = [open EXCEPT ![c] = TRUE]
  /\ thread' = [thread EXCEPT ![c] = LaunchThread]
  /\ UNCHANGED <<stop, queue, busy, offered, main, closing>>

(* Whether an admission of `kind` to chat c starts its thread. *)
Starts(c, kind) ==
  /\ Start = "admit"
  /\ thread[c] = "none"
  /\ kind = "typed" \/ MailStarts
  /\ StopGuard => ~stop[c]

(* The main loop offers chat c work of `kind`. A worker asked to stop       *)
(* refuses it. The chat may be open, or closed and still listed.            *)
Admit(c, kind) ==
  /\ main = "loop"
  /\ opened[c]
  /\ queue[c] < MaxWork
  /\ offered' = [offered EXCEPT ![c] = TRUE]
  /\ LET accepted == ~stop[c]
         queued == [queue EXCEPT ![c] = @ + 1]
     IN \/ \* The start, if any, succeeds.
           /\ thread' = IF Starts(c, kind) THEN [thread EXCEPT ![c] = "running"] ELSE thread
           /\ queue' = IF accepted THEN queued ELSE queue
        \/ \* The start fails. Started first, the admission fails before it
           \* queues; started after, the work is already queued.
           /\ SpawnFails
           /\ Starts(c, kind)
           /\ thread' = thread
           /\ queue' = IF accepted /\ ~StartFirst THEN queued ELSE queue
  /\ UNCHANGED <<opened, open, stop, busy, main, closing>>

(* Design b: a main loop pass starts the thread of a chat with queued work. *)
Sweep(c) ==
  /\ Start = "sweep"
  /\ main = "loop"
  /\ thread[c] = "none"
  /\ queue[c] > 0
  /\ ~stop[c]
  /\ thread' = [thread EXCEPT ![c] = "running"]
  /\ UNCHANGED <<opened, open, stop, queue, busy, offered, main, closing>>

(* `/close` asks chat c's worker to stop, then joins it; the main loop      *)
(* waits in between. The last open chat is not closed this way: closing it  *)
(* ends fx.                                                                 *)
CloseBegin(c) ==
  /\ main = "loop"
  /\ open[c]
  /\ \E d \in Chats \ {c} : open[d]
  /\ stop' = [stop EXCEPT ![c] = TRUE]
  /\ main' = "closing"
  /\ closing' = c
  /\ UNCHANGED <<opened, open, thread, queue, busy, offered>>

CloseJoin ==
  /\ main = "closing"
  /\ thread[closing] \in {"none", "ended"}
  /\ thread' = [thread EXCEPT ![closing] = IF @ = "ended" THEN "joined" ELSE "none"]
  /\ open' = [open EXCEPT ![closing] = FALSE]
  /\ main' = "loop"
  /\ UNCHANGED <<opened, stop, queue, busy, offered, closing>>

(* fx's end asks every worker to stop. *)
ExitBegin ==
  /\ main = "loop"
  /\ stop' = [c \in Chats |-> TRUE]
  /\ main' = "exiting"
  /\ UNCHANGED <<opened, open, thread, queue, busy, offered, closing>>

(* It joins each worker that ended by the deadline; one that still runs     *)
(* ends with the process.                                                   *)
ExitEnd ==
  /\ main = "exiting"
  /\ thread' = [c \in Chats |-> IF thread[c] = "ended" THEN "joined" ELSE thread[c]]
  /\ main' = "ended"
  /\ UNCHANGED <<opened, open, stop, queue, busy, offered, closing>>

-----------------------------------------------------------------------------
(* A chat's worker thread. *)

Take(c) ==
  /\ thread[c] = "running"
  /\ ~busy[c]
  /\ queue[c] > 0
  /\ ~stop[c]
  /\ busy' = [busy EXCEPT ![c] = TRUE]
  /\ queue' = [queue EXCEPT ![c] = @ - 1]
  /\ UNCHANGED <<opened, open, thread, stop, offered, main, closing>>

Finish(c) ==
  /\ busy[c]
  /\ busy' = [busy EXCEPT ![c] = FALSE]
  /\ UNCHANGED <<opened, open, thread, stop, queue, offered, main, closing>>

End(c) ==
  /\ thread[c] = "running"
  /\ ~busy[c]
  /\ stop[c]
  /\ thread' = [thread EXCEPT ![c] = "ended"]
  /\ UNCHANGED <<opened, open, stop, queue, busy, offered, main, closing>>

-----------------------------------------------------------------------------

Next ==
  \/ \E c \in Chats : Launch(c) \/ Sweep(c) \/ CloseBegin(c)
  \/ \E c \in Chats, kind \in Kinds : Admit(c, kind)
  \/ CloseJoin \/ ExitBegin \/ ExitEnd
  \/ \E c \in Chats : Take(c) \/ Finish(c) \/ End(c)

Fairness ==
  /\ \A c \in Chats : WF_vars(Take(c)) /\ WF_vars(Finish(c)) /\ WF_vars(End(c)) /\ WF_vars(Sweep(c))
  /\ WF_vars(CloseJoin)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Rules. *)

IdleHoldsNoThread == \A c \in Chats : ~offered[c] => thread[c] = "none"

NoStrandedWork == \A c \in Chats : (queue[c] > 0 /\ ~stop[c]) => thread[c] = "running"

JoinedWhenClosed == \A c \in Chats : (opened[c] /\ ~open[c]) => thread[c] \in {"none", "joined"}

WorkRuns == \A c \in Chats : (queue[c] > 0) ~> (queue[c] = 0 \/ stop[c])
=============================================================================
