---- MODULE OwnerWake ----
\* The owner thread's nap after it held a start for a retired host.
\*
\* Code (vercel-labs/fx), src/core/mcp_host/runtime.zig: `run` (the owner's loop: drain, flush, waitMs, engine.next),
\* `drain` (a start that could run a server waits while `retiring` is not 0 and this runtime is not itself retired),
\* `waitMs` (a nap of 50 ms while something is held, else `idle_wait_ms`, 1 s), `post` (rings the engine's bell),
\* `retiredServersGone` (the step of a retired runtime's `Runtime.teardown` once its owner stopped the servers and
\* ended, before it awaits its mod store cleanups, on the thread that runs `Host.destroy` or `Runtime.deinit`).
\*
\* `retiring` counts the retired runtimes in the whole program. It changes on other threads, and nothing wakes
\* a nap when it falls to 0. So the owner must nap short whenever drain held a start: its own decision, not the
\* count read again at waitMs, which can have fallen to 0 in between. `Hold` is that decision; with it FALSE the
\* nap is the 1 s of an idle owner, and the held start waits that long after the retired servers are gone (the
\* test "while a retired host's servers stop, nothing starts a server, and a cancel still gets through" fails
\* on a loaded macOS runner for it).
EXTENDS Naturals

CONSTANTS
    Hold,        \* the nap follows drain's own hold
    MaxRetires   \* retired runtimes, one after another

VARIABLES
    retiring,   \* 0 or 1: a retired runtime still stops its servers
    retires,    \* how many retired so far
    queue,      \* a start waits in the queue (the owner's `queue`, a held start included)
    held,       \* the owner's last drain left a start queued because of `retiring`
    started,    \* a start ran
    bell,       \* the engine's bell is rung: its next wait returns at once
    pc,         \* \"drain\", \"wait\", or \"sleep\" in `engine.next`
    nap         \* how long that sleep may last, in ms, 0 when none

vars == <<retiring, retires, queue, held, started, bell, pc, nap>>

TypeOK ==
    /\ retiring \in 0..1 /\ retires \in 0..MaxRetires
    /\ queue \in BOOLEAN /\ held \in BOOLEAN /\ started \in BOOLEAN /\ bell \in BOOLEAN
    /\ pc \in {"drain", "wait", "sleep"}
    /\ nap \in {0, 50, 1000}

Init ==
    /\ retiring = 1 /\ retires = 1
    /\ queue = FALSE /\ held = FALSE /\ started = FALSE /\ bell = FALSE
    /\ pc = "drain" /\ nap = 0

\* A caller posts a start; `post` rings the bell.
Post ==
    /\ ~queue /\ ~started
    /\ queue' = TRUE /\ bell' = TRUE
    /\ UNCHANGED <<retiring, retires, held, started, pc, nap>>

\* Another runtime is replaced: its servers stop on a thread of its own.
Retire ==
    /\ retiring = 0 /\ retires < MaxRetires
    /\ retiring' = 1 /\ retires' = retires + 1
    /\ UNCHANGED <<queue, held, started, bell, pc, nap>>

\* `retiredServersGone`: its servers are gone. Nothing rings the owners' bells.
RetireEnds ==
    /\ retiring = 1
    /\ retiring' = 0
    /\ UNCHANGED <<retires, queue, held, started, bell, pc, nap>>

\* drain: a start waits while a retired runtime still stops its servers, else it runs.
Drain ==
    /\ pc = "drain"
    /\ IF queue /\ retiring = 1
       THEN /\ held' = TRUE
            /\ UNCHANGED <<queue, started>>
       ELSE /\ held' = FALSE
            /\ queue' = FALSE
            /\ started' = (started \/ queue)
    /\ pc' = "wait"
    /\ UNCHANGED <<retiring, retires, bell, nap>>

\* waitMs: 50 ms while a retired runtime stops (or, with Hold, while drain held a start), else 1 s.
Wait ==
    /\ pc = "wait"
    /\ nap' = IF retiring = 1 \/ (Hold /\ held) THEN 50 ELSE 1000
    /\ pc' = "sleep"
    /\ UNCHANGED <<retiring, retires, queue, held, started, bell>>

\* engine.next returns: its time ran out, or the bell rang.
Wake ==
    /\ pc = "sleep"
    /\ pc' = "drain" /\ nap' = 0 /\ bell' = FALSE
    /\ UNCHANGED <<retiring, retires, queue, held, started>>

Next == Post \/ Retire \/ RetireEnds \/ Drain \/ Wait \/ Wake \/ UNCHANGED vars

Fairness == WF_vars(Drain) /\ WF_vars(Wait) /\ WF_vars(Wake) /\ WF_vars(RetireEnds)

Spec == Init /\ [][Next]_vars /\ Fairness

\* A start that waits in the queue is looked at again within the short nap, or the bell is rung for it.
HeldStartLooksAgainSoon == (pc = "sleep" /\ queue /\ ~bell) => nap <= 50

\* A start that waits in the queue runs, once no retired runtime is left.
HeldStartRuns == queue ~> started
====
