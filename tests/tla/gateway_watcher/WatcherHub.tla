---------------------------- MODULE WatcherHub ----------------------------
(***************************************************************************)
(* Shared single-task cancel watcher hub (`GatewayCancelWatcher` and       *)
(* `watcher_hub` in `src/gateway/client.zig`).                             *)
(*                                                                         *)
(* Concurrent request callers share one `io.concurrent` task instead of    *)
(* spawning one task per request. Under `hub.mutex`, `hub_state` is:       *)
(*   - "idle":     `hub_task = 0`, `entries = {}`, no live task.           *)
(*   - "running":  `hub_task /= 0`, at most one live task sweeps entries.  *)
(*   - "stopping": `hub_task = 0`, one caller is awaiting `task.await`     *)
(*                 outside `hub.mutex`.                                    *)
(*                                                                         *)
(* Before calling `step` unlocked on an entry `c`, the task sets           *)
(* `task_in_step[g] = c`. `UnregisterStart` waits while `c` is in step     *)
(* (or while `c` is neither finished nor marked done), removes and frees   *)
(* `c`, and when `entries` becomes empty takes `hub_task` (`hub_task' = 0` *)
(* and `hub_state' = "stopping"`). The watcher task never mutates          *)
(* `hub_state` or `hub_task`; it exits only when it sees `entries = {}`    *)
(* under `hub.mutex`. After `task.await` returns, `UnregisterJoinDone`     *)
(* re-locks, sets `hub_state' = "idle"`, and broadcasts to waiters.        *)
(* `RegisterFail` models `io.concurrent` returning an error on the         *)
(* idle-to-running transition: the entry is removed and the hub stays      *)
(* "idle".                                                                 *)
(*                                                                         *)
(* Planted defects (each in `watcher-hub-mutation-*.cfg`):                 *)
(*   - MutNoWaitInStep:    skip waiting for `in_step /= c` (NoUseAfterFree)*)
(*   - MutNoWaitStopping:  register while "stopping" (NoDoubleTask)        *)
(*   - MutNoBroadcastIdle: omit broadcast on -> "idle" (temporal)          *)
(*   - MutNoTakeTask:      keep `hub_task` when stopping (NoDoubleJoin)    *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Callers,
    MaxGen,
    MutNoWaitInStep,
    MutNoWaitStopping,
    MutNoBroadcastIdle,
    MutNoTakeTask

VARIABLES
    hub_state,
    hub_task,
    gen,
    live,
    task_in_step,
    awaited,
    entries,
    finished,
    done_set,
    freed,
    pc,
    join_gen,
    woken_idle

vars == <<
    hub_state, hub_task, gen, live, task_in_step, awaited,
    entries, finished, done_set, freed, pc, join_gen, woken_idle
>>

Gens == 1..MaxGen
CallerOrNone == Callers \cup {0}
GenOrNone == 0..MaxGen
InStepCallers == { task_in_step[g] : g \in live } \ {0}

TypeOK ==
    /\ hub_state \in {"idle", "running", "stopping"}
    /\ hub_task \in GenOrNone
    /\ gen \in GenOrNone
    /\ live \subseteq Gens
    /\ task_in_step \in [Gens -> CallerOrNone]
    /\ awaited \in [Gens -> 0..Cardinality(Callers)]
    /\ entries \subseteq Callers
    /\ finished \subseteq Callers
    /\ done_set \subseteq Callers
    /\ freed \subseteq Callers
    /\ pc \in [Callers -> {"idle", "wait_stopping", "registered", "want_unreg", "joining", "done"}]
    /\ join_gen \in [Callers -> GenOrNone]
    /\ woken_idle \subseteq Callers

Init ==
    /\ hub_state = "idle"
    /\ hub_task = 0
    /\ gen = 0
    /\ live = {}
    /\ task_in_step = [g \in Gens |-> 0]
    /\ awaited = [g \in Gens |-> 0]
    /\ entries = {}
    /\ finished = {}
    /\ done_set = {}
    /\ freed = {}
    /\ pc = [c \in Callers |-> "idle"]
    /\ join_gen = [c \in Callers |-> 0]
    /\ woken_idle = {}

InsertAndMaybeSpawn(c) ==
    /\ entries' = entries \cup {c}
    /\ IF hub_state = "running"
       THEN UNCHANGED <<hub_state, hub_task, gen, live>>
       ELSE IF hub_task = 0 \/ MutNoWaitStopping
            THEN /\ gen < MaxGen
                 /\ gen' = gen + 1
                 /\ live' = live \cup {gen + 1}
                 /\ hub_task' = gen + 1
                 /\ hub_state' = "running"
            ELSE /\ hub_state' = "running"
                 /\ UNCHANGED <<hub_task, gen, live>>
    /\ pc' = [pc EXCEPT ![c] = "registered"]
    /\ woken_idle' = woken_idle \ {c}

\* Caller enters `start`. If the hub is stopping, wait on `cond` (unless mutated).
Register(c) ==
    /\ pc[c] = "idle"
    /\ IF hub_state = "stopping" /\ ~MutNoWaitStopping
       THEN /\ pc' = [pc EXCEPT ![c] = "wait_stopping"]
            /\ woken_idle' = woken_idle \ {c}
            /\ UNCHANGED <<hub_state, hub_task, gen, live, entries>>
       ELSE InsertAndMaybeSpawn(c)
    /\ UNCHANGED <<task_in_step, awaited, finished, done_set, freed, join_gen>>

\* Waiting caller wakes from `cond` after a broadcast on `-> "idle"`.
RegisterWake(c) ==
    /\ pc[c] = "wait_stopping"
    /\ c \in woken_idle
    /\ IF hub_state = "stopping" /\ ~MutNoWaitStopping
       THEN /\ woken_idle' = woken_idle \ {c}
            /\ UNCHANGED <<hub_state, hub_task, gen, live, entries, pc>>
       ELSE InsertAndMaybeSpawn(c)
    /\ UNCHANGED <<task_in_step, awaited, finished, done_set, freed, join_gen>>

\* `io.concurrent` fails on the 0 -> 1 spawn: remove entry, stay "idle".
RegisterFail(c) ==
    /\ (pc[c] = "idle" \/ (pc[c] = "wait_stopping" /\ c \in woken_idle))
    /\ hub_state = "idle"
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ woken_idle' = woken_idle \ {c}
    /\ UNCHANGED <<hub_state, hub_task, gen, live, task_in_step, awaited,
                   entries, finished, done_set, freed, join_gen>>

\* Live task picks an unfinished entry under `mutex` and unlocks to step it.
StepPick(g, c) ==
    /\ g \in live
    /\ task_in_step[g] = 0
    /\ c \in entries
    /\ c \notin finished
    /\ task_in_step' = [task_in_step EXCEPT ![g] = c]
    /\ UNCHANGED <<hub_state, hub_task, gen, live, awaited,
                   entries, finished, done_set, freed, pc, join_gen, woken_idle>>

\* Live task re-locks `mutex`, records terminal result if any, and clears `in_step`.
StepDone(g) ==
    /\ g \in live
    /\ task_in_step[g] \in Callers
    /\ LET c == task_in_step[g] IN
       /\ task_in_step' = [task_in_step EXCEPT ![g] = 0]
       /\ IF c \in done_set
          THEN finished' = finished \cup {c}
          ELSE \E is_done \in BOOLEAN :
               finished' = IF is_done THEN finished \cup {c} ELSE finished
    /\ UNCHANGED <<hub_state, hub_task, gen, live, awaited,
                   entries, done_set, freed, pc, join_gen, woken_idle>>

\* Live task sees `entries = {}` under `mutex` and returns without touching
\* `hub_state` or `hub_task`.
TaskExit(g) ==
    /\ g \in live
    /\ task_in_step[g] = 0
    /\ entries = {}
    /\ live' = live \ {g}
    /\ UNCHANGED <<hub_state, hub_task, gen, task_in_step, awaited,
                   entries, finished, done_set, freed, pc, join_gen, woken_idle>>

\* Caller sets `done` and calls `await`.
RequestStop(c) ==
    /\ pc[c] = "registered"
    /\ done_set' = done_set \cup {c}
    /\ pc' = [pc EXCEPT ![c] = "want_unreg"]
    /\ UNCHANGED <<hub_state, hub_task, gen, live, task_in_step, awaited,
                   entries, finished, freed, join_gen, woken_idle>>

\* Caller calls `await` once its entry is already terminal (without setting `done`).
RequestAwaitFinished(c) ==
    /\ pc[c] = "registered"
    /\ c \in finished
    /\ pc' = [pc EXCEPT ![c] = "want_unreg"]
    /\ UNCHANGED <<hub_state, hub_task, gen, live, task_in_step, awaited,
                   entries, finished, done_set, freed, join_gen, woken_idle>>

\* Caller waits until `c` is not in step (and is finished or done), removes and
\* frees `c`, and takes `hub_task` if `entries` became empty.
UnregisterStart(c) ==
    /\ pc[c] = "want_unreg"
    /\ (c \in finished \/ c \in done_set)
    /\ (~MutNoWaitInStep => c \notin InStepCallers)
    /\ LET rem == entries \ {c} IN
       /\ entries' = rem
       /\ freed' = freed \cup {c}
       /\ IF rem = {}
          THEN /\ hub_task \in Gens
               /\ join_gen' = [join_gen EXCEPT ![c] = hub_task]
               /\ awaited' = [awaited EXCEPT ![hub_task] = @ + 1]
               /\ hub_task' = IF MutNoTakeTask THEN hub_task ELSE 0
               /\ hub_state' = "stopping"
               /\ pc' = [pc EXCEPT ![c] = "joining"]
          ELSE /\ pc' = [pc EXCEPT ![c] = "done"]
               /\ UNCHANGED <<hub_state, hub_task, join_gen, awaited>>
    /\ UNCHANGED <<gen, live, task_in_step, finished, done_set, woken_idle>>

\* After `task.await` returns outside `mutex`, re-lock, set "idle", broadcast.
UnregisterJoinDone(c) ==
    /\ pc[c] = "joining"
    /\ join_gen[c] \in Gens
    /\ join_gen[c] \notin live
    /\ hub_state' = "idle"
    /\ woken_idle' = IF MutNoBroadcastIdle
                     THEN woken_idle
                     ELSE woken_idle \cup { w \in Callers : pc[w] = "wait_stopping" }
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ join_gen' = [join_gen EXCEPT ![c] = 0]
    /\ UNCHANGED <<hub_task, gen, live, task_in_step, awaited,
                   entries, finished, done_set, freed>>

Next ==
    \/ \E c \in Callers :
           \/ Register(c)
           \/ RegisterWake(c)
           \/ RegisterFail(c)
           \/ RequestStop(c)
           \/ RequestAwaitFinished(c)
           \/ UnregisterStart(c)
           \/ UnregisterJoinDone(c)
    \/ \E g \in Gens :
           \/ (\E c \in Callers : StepPick(g, c))
           \/ StepDone(g)
           \/ TaskExit(g)

Fairness ==
    /\ \A c \in Callers :
           /\ WF_vars(RegisterWake(c))
           /\ WF_vars(UnregisterStart(c))
           /\ WF_vars(UnregisterJoinDone(c))
    /\ \A g \in Gens :
           /\ WF_vars(StepDone(g))
           /\ WF_vars(TaskExit(g))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety invariants ----

NoDoubleTask == Cardinality(live) <= 1

NoUseAfterFree == InStepCallers \cap freed = {}

NoOrphanTask == hub_state = "idle" => (entries = {} /\ live = {})

NoDoubleJoin ==
    /\ \A g \in Gens : awaited[g] <= 1
    /\ Cardinality({ c \in Callers : pc[c] = "joining" }) <= 1

\* ---- Temporal properties ----

EntriesBecomeRunning == [](entries /= {} => <>(hub_state = "running"))

UnregisterFinishes == \A c \in Callers : (pc[c] = "want_unreg") ~> (pc[c] = "done")

WaitersWake == \A c \in Callers : (pc[c] = "wait_stopping") ~> (pc[c] \in {"registered", "done"})

EventuallyIdle == (\A c \in Callers : pc[c] \in {"idle", "done"}) ~> (hub_state = "idle" \/ entries /= {})

Progress ==
    /\ EntriesBecomeRunning
    /\ UnregisterFinishes
    /\ WaitersWake
    /\ EventuallyIdle

=============================================================================
