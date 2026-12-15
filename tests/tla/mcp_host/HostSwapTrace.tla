---- MODULE HostSwapTrace ----
\* Trace wrapper for HostSwap.tla. host-swap.test.ts generates TraceObs from what
\* the harness saw of a real fx shell (tests/tla/drivers/mcp_host/):
\*   swap {to}      the host was replaced: `to` is "host" (a host loaded, the first one
\*                  or one after the last server went) or "none" (the last server was
\*                  removed). The harness records it as it types `/mcp remove` or `add`,
\*                  and for the host the shell loads at the start.
\*   acquire {op}   a call began on the fixture server (its log's call_start): the
\*                  operation leased the host before that, with no other record between.
\*   release {op}   the call ended (call_end): fx releases the lease right after it.
\*   start {}       a fixture server process started (its pid log)
\*   exit {}        a fixture server process exited at the end of its stdin
\* Use, the stop of a host, and its end are hidden steps. `bad` collects the stated
\* safety properties broken on the way; trace.ts asks whether some complete match
\* keeps them all.
EXTENDS HostSwap, TraceObs, Sequences

VARIABLES i, bad

Viol ==
    (IF NoUseOfStoppedHost THEN {} ELSE {"NoUseOfStoppedHost"}) \cup
    (IF NoServerBesideRetired THEN {} ELSE {"NoServerBesideRetired"}) \cup
    (IF LeasesCounted THEN {} ELSE {"LeasesCounted"})

Step(rec) ==
    CASE rec.event = "swap" -> IF rec.data.to = "none" THEN Swap(None) ELSE \E h \in Hosts : Swap(h)
      [] rec.event = "acquire" -> Acquire(rec.data.op)
      [] rec.event = "release" -> Release(rec.data.op)
      [] rec.event = "start" -> \E h \in Hosts : Start(h)
      [] rec.event = "exit" -> \E h \in Hosts : Exit(h)
      [] OTHER -> FALSE

Hidden ==
    \/ \E o \in Ops : Use(o)
    \/ \E h \in Hosts : Stop(h) \/ Destroyed(h)

TraceInit == Init /\ i = 0 /\ bad = Viol

TraceNext ==
    \/ /\ i < Len(ObsTrace)
       /\ Step(ObsTrace[i + 1])
       /\ i' = i + 1
       /\ bad' = bad \cup Viol'
    \/ /\ Hidden
       /\ UNCHANGED i
       /\ bad' = bad \cup Viol'

\* Sentinels (trace.ts): violated exactly when a complete match exists, one
\* that keeps every stated property, or one that breaks one.
NotDone == i < Len(ObsTrace)
NotDoneClean == i < Len(ObsTrace) \/ bad # {}
NotDoneDirty == i < Len(ObsTrace) \/ bad = {}
====
