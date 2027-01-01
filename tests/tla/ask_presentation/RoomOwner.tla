---------------------------- MODULE RoomOwner ----------------------------
(***************************************************************************)
(* Who owns fx ask's terminal output (src/ui/ask_presentation.zig): the    *)
(* room task, which sends what a busy terminal is owed while no push comes,*)
(* or the takers, the callers that wait for the terminal themselves        *)
(* (finish, an outside prompt, teardown). One record under the presenter's *)
(* lock holds both: `takers`, and the task's life `room`. A push that      *)
(* leaves bytes owed starts a task when no taker is registered. The task   *)
(* decides to end under the lock and marks it (exiting) before its last    *)
(* unlock, and never takes the lock again. A start that finds it exiting   *)
(* retires its future to one slot, first awaiting a future already there   *)
(* (it only returns), and starts a new task; a taker awaits it too.        *)
(* A taker registers, and stops a running task: it marks it stopping,      *)
(* wakes it, and awaits it with the lock released; a second taker that     *)
(* finds it stopping waits on a condition of the lock until it is stopped. *)
(* A Ctrl+C sets a flag, with no lock, and the task ends on its next step. *)
(*                                                                          *)
(* Variant \"design\" is the record above. \"mutant_double_await\": a taker  *)
(* that finds the task stopping awaits it too. \"mutant_lost_start\": the   *)
(* task clears its running mark after its last unlock, as fx did before,   *)
(* so a push in between sees it running and starts none.                   *)
(* "mutant_drop_retired": a start overwrites a full slot, so a task is     *)
(* never awaited.                                                          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Takers, Teardown, MaxPush, MaxGen, Variant

VARIABLES lock, room, gen, live, tpc, awaited, takers, tk, owed, pushes, cancel, retired

vars == <<lock, room, gen, live, tpc, awaited, takers, tk, owed, pushes, cancel, retired>>
Gens == 1..MaxGen

TypeOK ==
    /\ lock \in {"free", "push", "task"} \cup Takers
    /\ room \in {"stopped", "running", "exiting", "stopping"}
    /\ gen \in 0..MaxGen /\ live \subseteq Gens
    /\ tpc \in [Gens -> {"none", "lock", "locked", "wait", "clear", "return", "gone"}]
    /\ awaited \in [Gens -> 0..3] /\ takers \in 0..Cardinality(Takers)
    /\ tk \in [Takers -> {"idle", "check", "awaiting", "relock", "waitcond", "holding", "done"}]
    /\ owed \in BOOLEAN /\ pushes \in 0..MaxPush /\ cancel \in BOOLEAN /\ retired \in 0..MaxGen

Init ==
    /\ lock = "free" /\ room = "stopped" /\ gen = 0 /\ live = {}
    /\ tpc = [g \in Gens |-> "none"] /\ awaited = [g \in Gens |-> 0]
    /\ takers = 0 /\ tk = [t \in Takers |-> "idle"]
    /\ owed = FALSE /\ pushes = 0 /\ cancel = FALSE /\ retired = 0

\* A start, under the lock. A task that decided to end is retired to the one
\* slot; a future already there is awaited first (it only returns). A
\* running task sees the new bytes on its next step.
StartOrKeep ==
    IF takers > 0 \/ cancel \/ room = "running" \/ gen = MaxGen
    THEN UNCHANGED <<room, gen, live, tpc, awaited, retired>>
    ELSE /\ (room = "exiting" /\ retired # 0 /\ Variant # "mutant_drop_retired") => retired \notin live
         /\ awaited' = IF room = "exiting" /\ retired # 0 /\ Variant # "mutant_drop_retired"
                       THEN [awaited EXCEPT ![retired] = @ + 1] ELSE awaited
         /\ retired' = IF room = "exiting" THEN gen ELSE retired
         /\ gen' = gen + 1 /\ live' = live \cup {gen + 1}
         /\ tpc' = [tpc EXCEPT ![gen + 1] = "lock"] /\ room' = "running"

Push ==
    /\ lock = "free" /\ pushes < MaxPush /\ tk[Teardown] = "idle"
    /\ owed' = TRUE /\ pushes' = pushes + 1 /\ StartOrKeep
    /\ UNCHANGED <<lock, takers, tk, cancel>>

TaskLock(g) == /\ tpc[g] = "lock" /\ lock = "free" /\ lock' = "task"
               /\ tpc' = [tpc EXCEPT ![g] = "locked"]
               /\ UNCHANGED <<retired, room, gen, live, awaited, takers, tk, owed, pushes, cancel>>

\* Under the lock: send what is owed (the terminal takes all or some), then
\* wait for room, or end because nothing waits, a taker stops it, or Ctrl+C.
TaskStep(g) ==
    /\ tpc[g] = "locked" /\ lock' = "free"
    /\ IF room = "stopping" \/ cancel
       THEN /\ room' = IF room = "stopping" THEN room ELSE "exiting"
            /\ tpc' = [tpc EXCEPT ![g] = "return"] /\ UNCHANGED owed
       ELSE \E left \in BOOLEAN :
              /\ owed' = (owed /\ left)
              /\ IF owed' THEN /\ tpc' = [tpc EXCEPT ![g] = "wait"] /\ UNCHANGED room
                 ELSE IF Variant = "mutant_lost_start"
                      THEN /\ tpc' = [tpc EXCEPT ![g] = "clear"] /\ UNCHANGED room
                      ELSE /\ tpc' = [tpc EXCEPT ![g] = "return"] /\ room' = "exiting"
    /\ UNCHANGED <<retired, gen, live, awaited, takers, tk, pushes, cancel>>

TaskWake(g) == /\ tpc[g] = "wait" /\ tpc' = [tpc EXCEPT ![g] = "lock"]
               /\ UNCHANGED <<retired, lock, room, gen, live, awaited, takers, tk, owed, pushes, cancel>>

\* The mutant's late clear, with no lock.
TaskClear(g) == /\ tpc[g] = "clear" /\ tpc' = [tpc EXCEPT ![g] = "return"]
                /\ room' = IF room = "running" THEN "stopped" ELSE room
                /\ UNCHANGED <<retired, lock, gen, live, awaited, takers, tk, owed, pushes, cancel>>

TaskReturn(g) == /\ tpc[g] = "return" /\ tpc' = [tpc EXCEPT ![g] = "gone"] /\ live' = live \ {g}
                 /\ UNCHANGED <<retired, lock, room, gen, awaited, takers, tk, owed, pushes, cancel>>

SetTk(t, s) == tk' = [tk EXCEPT ![t] = s]

\* Teardown comes last, after every other taker; no push comes after it.
TakerRegister(t) == /\ tk[t] = "idle" /\ lock = "free" /\ lock' = t /\ takers' = takers + 1
                    /\ t = Teardown => \A o \in Takers \ {t} : tk[o] = "done"
                    /\ SetTk(t, "check") /\ UNCHANGED <<retired, room, gen, live, tpc, awaited, owed, pushes, cancel>>

\* A retired task is awaited before the taker holds the terminal.
TakerAwaitRetired(t) == /\ tk[t] = "check" /\ lock = t /\ retired # 0 /\ retired \notin live
                        /\ awaited' = [awaited EXCEPT ![retired] = @ + 1] /\ retired' = 0
                        /\ UNCHANGED <<lock, room, gen, live, tpc, takers, tk, owed, pushes, cancel>>

TakerCheck(t) ==
    /\ tk[t] = "check" /\ lock = t /\ retired = 0
    /\ CASE room = "running" -> /\ room' = "stopping" /\ lock' = "free" /\ SetTk(t, "awaiting")
                                /\ UNCHANGED awaited
         [] room = "stopping" -> /\ lock' = "free" /\ UNCHANGED <<retired, room, awaited>>
                                 /\ SetTk(t, IF Variant = "mutant_double_await" THEN "awaiting" ELSE "waitcond")
         [] room = "exiting" -> /\ gen \notin live /\ awaited' = [awaited EXCEPT ![gen] = @ + 1]
                                /\ room' = "stopped" /\ SetTk(t, "holding") /\ UNCHANGED lock
         [] room = "stopped" -> /\ SetTk(t, "holding") /\ UNCHANGED <<lock, room, awaited>>
    /\ UNCHANGED <<retired, gen, live, tpc, takers, owed, pushes, cancel>>

TakerAwait(t) == /\ tk[t] = "awaiting" /\ gen \notin live
                 /\ awaited' = [awaited EXCEPT ![gen] = @ + 1] /\ SetTk(t, "relock")
                 /\ UNCHANGED <<retired, lock, room, gen, live, tpc, takers, owed, pushes, cancel>>

TakerRelock(t) == /\ tk[t] = "relock" /\ lock = "free" /\ lock' = t
                  /\ room' = "stopped" /\ SetTk(t, "check")
                  /\ UNCHANGED <<retired, gen, live, tpc, awaited, takers, owed, pushes, cancel>>

\* The condition wait ends once the stopping task is stopped.
TakerWoken(t) == /\ tk[t] = "waitcond" /\ room # "stopping" /\ lock = "free" /\ lock' = t
                 /\ SetTk(t, "check") /\ UNCHANGED <<retired, room, gen, live, tpc, awaited, takers, owed, pushes, cancel>>

\* It waits for the terminal itself (all owed goes out, unless Ctrl+C), then releases.
TakerRelease(t) == /\ tk[t] = "holding" /\ lock = t /\ lock' = "free" /\ takers' = takers - 1
                   /\ owed' = (owed /\ cancel) /\ SetTk(t, "done")
                   /\ UNCHANGED <<retired, room, gen, live, tpc, awaited, pushes, cancel>>

CtrlC == /\ ~cancel /\ cancel' = TRUE
         /\ UNCHANGED <<retired, lock, room, gen, live, tpc, awaited, takers, tk, owed, pushes>>

Done == /\ \A t \in Takers : tk[t] = "done" /\ UNCHANGED vars

Next == \/ Push \/ CtrlC \/ Done
        \/ \E g \in Gens : TaskLock(g) \/ TaskStep(g) \/ TaskWake(g) \/ TaskClear(g) \/ TaskReturn(g)
        \/ \E t \in Takers : TakerRegister(t) \/ TakerAwaitRetired(t) \/ TakerCheck(t) \/ TakerAwait(t) \/ TakerRelock(t)
                             \/ TakerWoken(t) \/ TakerRelease(t)

Fair == /\ \A g \in Gens : WF_vars(TaskLock(g) \/ TaskStep(g) \/ TaskWake(g) \/ TaskClear(g) \/ TaskReturn(g))
        \* A taker that waits for the lock gets it in time, as a mutex waiter does.
        /\ \A t \in Takers : SF_vars(TakerRegister(t)) /\ SF_vars(TakerRelock(t)) /\ SF_vars(TakerWoken(t))
        /\ \A t \in Takers : WF_vars(TakerAwaitRetired(t) \/ TakerCheck(t) \/ TakerAwait(t) \/ TakerRelease(t))
Spec == Init /\ [][Next]_vars /\ Fair

\* A task's future is awaited at most once.
NoDoubleAwait == \A g \in Gens : awaited[g] <= 1
\* While a taker writes, no task runs.
NoTaskWhileTaken == \A t \in Takers : tk[t] = "holding" => live = {}
\* Owed bytes with no taker and no Ctrl+C always have a running task.
NoLostStart == (lock = "free" /\ owed /\ takers = 0 /\ ~cancel /\ gen < MaxGen) => room = "running"
\* When teardown holds the terminal, every task started was awaited once.
NoneLeftAtTeardown == tk[Teardown] = "holding" => \A g \in 1..gen : awaited[g] = 1
\* Every taker gets the terminal, also behind a stopping task.
TakersEnd == <>(\A t \in Takers : tk[t] = "done")
=============================================================================
