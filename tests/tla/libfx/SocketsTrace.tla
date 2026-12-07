---- MODULE SocketsTrace ----
\* Trace validation: one observed run of a real libfx host (the SDK on the
\* native addon or on fx-core.wasm, or fx acp as the full-host control) is
\* replayed against the model Sockets.tla. TraceLog comes from the generated
\* SocketsObs module. Each element has the fields op, name, id, ans, ekind,
\* eby and offered, and ekind is "" when the step made no effect.
\*
\* A replayed step keeps the model's variables and checks only the structure
\* of what was observed: the call ids count up, a call is pending before it
\* runs, an answer follows an ask. The rules are not guards here. The
\* config's invariants judge every state, so a run the host never answered
\* fails AskWithoutPolicy and an SDK answer of "cancelled" fails
\* SdkAnswersYes. A trace that breaks a rule is therefore rejected with the
\* rule's name, not as a structural mismatch.
\*
\* The observed hosts fill no hooks socket, so a replay starts with hooksOn
\* FALSE and keeps the hook variables as Init set them. The lease part is off
\* (LeasesOn), so its variables keep their Init values too, as do the
\* provider part's (CredsOn): the observed runs show no model request's path,
\* and the authority part's (AuthorityOn): the observed hosts fill no live
\* tool authority.
\*
\* NotDone is a sentinel: TLC reporting it violated means every observation
\* was replayed. Exhausting the search without that violation means the
\* observations are not a behavior of the model's structure.
EXTENDS Sockets, SocketsObs, Sequences

VARIABLE i

traceVars == <<vars, i>>

EffAdd(o) == IF o.ekind = "" THEN effects ELSE effects \cup {[kind |-> o.ekind, by |-> o.eby]}

TReg(o) ==
    /\ o.name \in Names
    /\ o.name \notin registry
    /\ registry' = registry \cup {o.name}
    /\ effects' = EffAdd(o)
    /\ UNCHANGED <<policy, isSdk, providerOn, turnedOn, seenProviders, callName, nextId,
                   pending, unknownCall, asked, everAsked, answer, ran, errored, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

TPolicy(o) ==
    /\ policy = "none"
    /\ policy' = "some"
    /\ effects' = EffAdd(o)
    /\ UNCHANGED <<registry, isSdk, providerOn, turnedOn, seenProviders, callName, nextId,
                   pending, unknownCall, asked, everAsked, answer, ran, errored, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

TProvider(o) ==
    /\ o.name \in Providers
    /\ o.name \notin providerOn
    /\ providerOn' = providerOn \cup {o.name}
    /\ turnedOn' = turnedOn \cup {o.name}
    /\ effects' = EffAdd(o)
    /\ UNCHANGED <<registry, policy, isSdk, seenProviders, callName, nextId,
                   pending, unknownCall, asked, everAsked, answer, ran, errored, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* The model offers the names it lists as offered. A provider tool counts as
\* offered only when the observed request listed it.
TCall(o) ==
    /\ power = "on"
    /\ o.id = nextId + 1
    /\ o.name \in (Names \cup Providers)
    /\ nextId' = o.id
    /\ callName' = [callName EXCEPT ![o.id] = o.name]
    /\ pending' = pending \cup {o.id}
    /\ unknownCall' = IF Available(o.name) THEN unknownCall ELSE unknownCall \cup {o.id}
    /\ seenProviders' = seenProviders \cup (o.offered \cap Providers)
    /\ effects' = EffAdd(o)
    /\ UNCHANGED <<registry, policy, isSdk, providerOn, turnedOn, asked, everAsked, answer, ran, errored, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

TAsk(o) ==
    /\ o.id \in pending
    /\ o.id \notin asked
    /\ answer[o.id] = "none"
    /\ asked' = asked \cup {o.id}
    /\ everAsked' = everAsked \cup {o.id}
    /\ effects' = EffAdd(o)
    /\ UNCHANGED <<registry, policy, isSdk, providerOn, turnedOn, seenProviders, callName, nextId,
                   pending, unknownCall, answer, ran, errored, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

TAnswer(o) ==
    /\ o.id \in asked
    /\ o.ans \in Answers
    /\ answer' = [answer EXCEPT ![o.id] = o.ans]
    /\ asked' = asked \ {o.id}
    /\ effects' = EffAdd(o)
    /\ UNCHANGED <<registry, policy, isSdk, providerOn, turnedOn, seenProviders, callName, nextId,
                   pending, unknownCall, everAsked, ran, errored, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

TRun(o) ==
    /\ o.id \in pending
    /\ pending' = pending \ {o.id}
    /\ ran' = ran \cup {o.id}
    /\ effects' = EffAdd(o)
    /\ UNCHANGED <<registry, policy, isSdk, providerOn, turnedOn, seenProviders, callName, nextId,
                   unknownCall, asked, everAsked, answer, errored, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

TError(o) ==
    /\ o.id \in pending
    /\ pending' = pending \ {o.id}
    /\ errored' = errored \cup {o.id}
    /\ effects' = EffAdd(o)
    /\ UNCHANGED <<registry, policy, isSdk, providerOn, turnedOn, seenProviders, callName, nextId,
                   unknownCall, asked, everAsked, answer, ran, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

TPowerOff(o) ==
    /\ power = "on"
    /\ power' = "off"
    /\ ranAtOff' = ran
    /\ effects' = EffAdd(o)
    /\ UNCHANGED <<registry, policy, isSdk, providerOn, turnedOn, seenProviders, callName, nextId,
                   pending, unknownCall, asked, everAsked, answer, ran, errored, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

TStep(o) ==
    CASE o.op = "register" -> TReg(o)
      [] o.op = "policy" -> TPolicy(o)
      [] o.op = "provider" -> TProvider(o)
      [] o.op = "call" -> TCall(o)
      [] o.op = "ask" -> TAsk(o)
      [] o.op = "answer" -> TAnswer(o)
      [] o.op = "run" -> TRun(o)
      [] o.op = "error" -> TError(o)
      [] o.op = "poweroff" -> TPowerOff(o)
      [] OTHER -> FALSE

TraceInit == /\ Init
             /\ isSdk = TIsSdk
             /\ ~hooksOn
             /\ i = 0

TraceNext == /\ i < Len(TraceLog)
             /\ TStep(TraceLog[i + 1])
             /\ i' = i + 1

\* The safety half of UnregisteredIsToolError: a call to a name the host had
\* not made available never runs.
UnregisteredNeverRuns == \A c \in unknownCall : c \notin ran

\* The end half: once the trace is complete, every such call has its tool error.
UnregisteredEndsInError == (i = Len(TraceLog)) => (unknownCall \subseteq errored)

NotDone == i < Len(TraceLog)
=============================================================================
