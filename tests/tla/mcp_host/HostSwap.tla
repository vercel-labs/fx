---- MODULE HostSwap ----
\* A host swap while an MCP operation holds the old host's lease.
\*
\* Code (vercel-labs/fx):
\*   - src/core/app/app_mcp_runtime.zig: State.leaseHost, State.releaseHost,
\*     State.replaceHost and State.destroyHost. `host_mutex` guards `host`, each
\*     host's `leases` and its `retired` flag, so each of the three first is one
\*     step here. `Host.stop` runs after the unlock, so Stop is a step of its own.
\*   - src/core/mcp_host/host.zig: Host.retire, Host.stop (retire, then destroy on a
\*     thread of its own) and Host.destroy.
\*   - src/core/mcp_host/runtime.zig: Runtime.retire counts the host in the program's
\*     retired runtimes, Runtime.teardown ends the count (retiredServersGone) once the
\*     owner stopped the servers and ended, before it awaits the host's mod store
\*     cleanups and before Host.destroy frees the host, and a request that could start a
\*     server on a runtime that is not retired waits while any retired runtime is counted
\*     (Runtime.waitsForRetired). Destroyed(h) is that end of the count; the model has no
\*     memory or store, so the cleanup and the free after it are not steps.
\*
\* HostLifecycle.tla has one host, because a reload keeps its host. A new host comes
\* only when there was none or the last server went (src/builtins/mcp.zig loadHost:
\* no config and no note returns null without reloading or closing the reused host, a
\* failed reload in place starts a new host), and then the shell swaps hosts. That
\* question is about leases, so it has its own model. Once a retired host's leases
\* finish, Destroyed(h) (`Runtime.shutdown`) stops its servers and releases its mod
\* pins with collection (`tests/tla/mods/ModServe.tla` RemovedVersionsGo).
\*
\* Two hosts and no host (`None`): `cur` is the host the shell uses. A host is
\* created by the swap that publishes it, and each host is created once.
\*   - Swap(n)     replaceHost: publish n, retire the old host, and owe its stop
\*                 when no lease is held. It never waits for a lease.
\*   - Acquire(o)  leaseHost for an operation: with no host the operation
\*                 answers unavailable and holds nothing.
\*   - Use(o)      the operation uses the host it leased.
\*   - Release(o)  releaseHost: the last release of a retired host owes its stop.
\*   - Stop(h)     Host.stop: the host's servers start to stop.
\*   - Exit(h)     the server's process exits, Destroyed(h) ends the host.
\*   - Start(h)    a request starts the host's server. On a host that is not
\*                 retired it waits while a retired host is not gone.
\* One server per host stands for its servers: the question is whether a process
\* of an old host and one of the new run together, and one each shows it.
EXTENDS Naturals, FiniteSets

CONSTANTS
    Ops,       \* operations that lease the host once each (a tool call, `/mcp show`, a status refresh)
    MaxSwaps   \* bound on swaps

ASSUME Ops \subseteq Nat \ {0}
ASSUME MaxSwaps \in Nat

None == 0
Hosts == {1, 2}
Phases == {"unborn", "live", "stopping", "gone"}
OpStates == {"idle", "leased", "used", "finished"}
Procs == {"none", "up", "exited"}
MaxLeases == Cardinality(Ops)

VARIABLES
    cur,       \* the host the shell uses, or None
    phase,     \* [Hosts -> Phases]: unborn, live (its owner thread runs), stopping (Host.stop ran), gone
    retired,   \* [Hosts -> BOOLEAN]: replaced by a swap (Host.retire, and `retired`)
    owesStop,  \* [Hosts -> BOOLEAN]: the swap or the last release has to call Host.stop
    leases,    \* [Hosts -> 0..MaxLeases]: `leases`, guarded by the mutex
    proc,      \* [Hosts -> Procs]: the host's server process
    op,        \* [Ops -> OpStates]
    opHost,    \* [Ops -> Hosts \cup {None}]: the host an operation leased
    swaps      \* swaps so far, for the bound

vars == <<cur, phase, retired, owesStop, leases, proc, op, opHost, swaps>>

\* Retired hosts that are not gone: the program's retiring count.
Retiring == {h \in Hosts : retired[h] /\ phase[h] # "gone"}
Held(h) == {o \in Ops : op[o] \in {"leased", "used"} /\ opHost[o] = h}

TypeOK ==
    /\ cur \in Hosts \cup {None}
    /\ phase \in [Hosts -> Phases]
    /\ retired \in [Hosts -> BOOLEAN]
    /\ owesStop \in [Hosts -> BOOLEAN]
    /\ leases \in [Hosts -> 0..MaxLeases]
    /\ proc \in [Hosts -> Procs]
    /\ op \in [Ops -> OpStates]
    /\ opHost \in [Ops -> Hosts \cup {None}]
    /\ swaps \in 0..MaxSwaps

Init ==
    /\ cur = None
    /\ phase = [h \in Hosts |-> "unborn"]
    /\ retired = [h \in Hosts |-> FALSE]
    /\ owesStop = [h \in Hosts |-> FALSE]
    /\ leases = [h \in Hosts |-> 0]
    /\ proc = [h \in Hosts |-> "none"]
    /\ op = [o \in Ops |-> "idle"]
    /\ opHost = [o \in Ops |-> None]
    /\ swaps = 0

\* A swap goes to no host, or to a host that was never created.
SwapTarget(n) == n # cur /\ IF n = None THEN TRUE ELSE phase[n] = "unborn"

\* The swap's guard has no lease in it.
SwapGuard(n) ==
    /\ swaps < MaxSwaps  \* the bound
    /\ SwapTarget(n)

Swap(n) ==
    /\ SwapGuard(n)
    /\ cur' = n
    /\ swaps' = swaps + 1
    /\ phase' = IF n = None THEN phase ELSE [phase EXCEPT ![n] = "live"]
    /\ retired' = IF cur = None THEN retired ELSE [retired EXCEPT ![cur] = TRUE]
    /\ owesStop' = IF cur = None THEN owesStop ELSE [owesStop EXCEPT ![cur] = (leases[cur] = 0)]
    /\ UNCHANGED <<leases, proc, op, opHost>>

Acquire(o) ==
    /\ op[o] = "idle"
    /\ \/ /\ cur = None
          /\ op' = [op EXCEPT ![o] = "finished"]
          /\ UNCHANGED <<leases, opHost>>
       \/ \E h \in Hosts :
          /\ h = cur  \* the mutex: the host is read and leased in one step
          /\ leases[h] < MaxLeases
          /\ leases' = [leases EXCEPT ![h] = leases[h] + 1]
          /\ opHost' = [opHost EXCEPT ![o] = h]
          /\ op' = [op EXCEPT ![o] = "leased"]
    /\ UNCHANGED <<cur, phase, retired, owesStop, proc, swaps>>

Use(o) ==
    /\ op[o] = "leased"
    /\ op' = [op EXCEPT ![o] = "used"]
    /\ UNCHANGED <<cur, phase, retired, owesStop, leases, proc, opHost, swaps>>

Release(o) ==
    /\ op[o] \in {"leased", "used"}
    /\ LET h == opHost[o] IN
       /\ leases' = [leases EXCEPT ![h] = leases[h] - 1]
       /\ owesStop' = [owesStop EXCEPT ![h] = owesStop[h] \/ (retired[h] /\ leases[h] = 1)]
    /\ op' = [op EXCEPT ![o] = "finished"]
    /\ opHost' = [opHost EXCEPT ![o] = None]
    /\ UNCHANGED <<cur, phase, retired, proc, swaps>>

Stop(h) ==
    /\ owesStop[h] /\ phase[h] = "live"
    /\ phase' = [phase EXCEPT ![h] = "stopping"]
    /\ owesStop' = [owesStop EXCEPT ![h] = FALSE]
    /\ UNCHANGED <<cur, retired, leases, proc, op, opHost, swaps>>

Exit(h) ==
    /\ phase[h] = "stopping" /\ proc[h] = "up"
    /\ proc' = [proc EXCEPT ![h] = "exited"]
    /\ UNCHANGED <<cur, phase, retired, owesStop, leases, op, opHost, swaps>>

Destroyed(h) ==
    /\ phase[h] = "stopping" /\ proc[h] # "up"
    /\ phase' = [phase EXCEPT ![h] = "gone"]
    /\ UNCHANGED <<cur, retired, owesStop, leases, proc, op, opHost, swaps>>

Start(h) ==
    /\ phase[h] = "live" /\ proc[h] = "none"
    /\ (retired[h] \/ Retiring = {})  \* Runtime.waitsForRetired
    /\ proc' = [proc EXCEPT ![h] = "up"]
    /\ UNCHANGED <<cur, phase, retired, owesStop, leases, op, opHost, swaps>>

Next ==
    \/ \E n \in Hosts \cup {None} : Swap(n)
    \/ \E o \in Ops : Acquire(o) \/ Use(o) \/ Release(o)
    \/ \E h \in Hosts : Stop(h) \/ Exit(h) \/ Destroyed(h) \/ Start(h)

\* An operation that holds its lease finishes and releases it (a call returns, or fails),
\* and a stop the code owes is made.
Fairness ==
    /\ \A o \in Ops : WF_vars(Release(o))
    /\ \A h \in Hosts : WF_vars(Stop(h)) /\ WF_vars(Exit(h)) /\ WF_vars(Destroyed(h))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety the code keeps ----

\* No operation holds a host that stopped: a host stops only when no lease is held.
NoUseOfStoppedHost == \A o \in Ops : op[o] \in {"leased", "used"} => phase[opHost[o]] = "live"

\* The swap is never held back: whenever a host or no host is there to swap to
\* and the bound allows, a swap can happen, whatever leases are held.
SwapAlwaysEnabled ==
    (swaps < MaxSwaps /\ \E n \in Hosts \cup {None} : SwapTarget(n))
        => ENABLED (\E n \in Hosts \cup {None} : Swap(n))

\* A host that is not retired runs a server only when no process of another host runs:
\* the new host starts none beside a retired host's.
NoServerBesideRetired ==
    \A h \in Hosts : (~retired[h] /\ proc[h] = "up") => \A g \in Hosts \ {h} : proc[g] # "up"

\* The count of leases is the operations that hold one.
LeasesCounted == \A h \in Hosts : leases[h] = Cardinality(Held(h))

\* ---- Liveness, under the fairness above ----

\* A retired host with no lease stops.
RetiredHostStops == \A h \in Hosts : (retired[h] /\ leases[h] = 0) ~> phase[h] \in {"stopping", "gone"}

\* Every lease is released.
EveryLeaseReleased == \A h \in Hosts : (leases[h] > 0) ~> leases[h] = 0
====
