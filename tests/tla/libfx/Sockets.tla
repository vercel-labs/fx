---- MODULE Sockets ----
\* One libfx session and its host: the "every socket empty" rules of
\* docs/fx-architect/doc.md section 3, decisions 3, 4, 21 and 24. The build
\* switches of #2623 and #2680 are size work and play no part here.
\*
\* libfx starts with no tools and no provider tool on. The host registers
\* tools at runtime, turns provider tools on, and may set a permission policy.
\* With no policy, libfx asks the host before every tool call it runs, and the
\* SDK, as the host, answers yes. A provider tool runs at the provider, so libfx
\* asks nothing about it: the host's turn-on is the host's consent (decision 3). A call to a name the host did not register ends with a
\* tool error. libfx makes no file, process or network effect of its own:
\* every effect is made by a host tool or by a host power, such as a provider
\* tool the host turned on.
\*
\* Mode is what libfx does with a call when no policy is set. "ask" is the
\* design, and since F12 it is libfx's default: it asks the host. "auto" is what
\* libfx did before F12: the default mode ran a dynamic tool after an automatic
\* review, with no question to the host (src/core/tooling/tool_admission.zig:1519-1546,
\* see sockets-today.cfg). fx acp keeps auto as its own default, and that mode is
\* fx's policy.
\* SdkAnswer is the answer the SDK gives when the app set no policy: "yes"
\* (decision 24), or "cancelled", which sdk/engine.js sends when the app has
\* no onPermission (sdk/engine.js:1782-1786).
\*
\* The model keeps a call in pending until it has an outcome: it ran, or it
\* ended with a tool error. Bug selects one planted defect, or "none".
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxCalls,   \* calls the model can make in one run
    Names,      \* tool names a model can call, registered or not
    Providers,  \* provider tool names
    Mode,       \* "ask" (design) or "auto" (today)
    SdkAnswer,  \* the SDK's answer with no policy: "yes" or "cancelled"
    Bug         \* "none", or one planted defect

Bugs == {"none", "start_provider", "builtin_tool", "run_unanswered",
         "sdk_answers_no", "no_unknown_error", "offer_all", "own_effect",
         "run_after_off", "unoffered_runs", "answer_reused"}

ASSUME MaxCalls \in Nat /\ Mode \in {"ask", "auto"} /\ SdkAnswer \in {"yes", "cancelled"} /\ Bug \in Bugs

VARIABLES
    registry,       \* tool names the host registered
    policy,         \* "none" or "some": the host's permission policy
    isSdk,          \* TRUE when the host is the SDK
    providerOn,     \* provider tools the host has on now
    turnedOn,       \* history: provider tools the host ever turned on
    seenProviders,  \* history: provider tools the model was offered
    callName,       \* [Ids -> tool name the model called, or "none"]
    nextId,         \* calls the model has made
    pending,        \* calls with no outcome yet
    unknownCall,    \* calls to a name the host had not made available when called
    asked,          \* calls the host was asked about and has not answered
    everAsked,      \* history: calls the host was ever asked about
    answer,         \* [Ids -> "none", "yes", "no" or "cancelled"]
    ran,            \* calls whose tool ran
    errored,        \* calls that ended with a tool error
    effects,        \* set of [kind, by] records
    power,          \* "on" or "off"
    ranAtOff,       \* history: calls that had run when power went off
    startSnap       \* history: <<registry, providerOn>> as Init set them

hostVars == <<registry, policy, isSdk, providerOn, turnedOn>>
modelVars == <<seenProviders, callName, nextId, pending, unknownCall>>
resultVars == <<asked, everAsked, answer, ran, errored, effects>>
vars == <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap>>

Ids == 1..MaxCalls
Answers == {"yes", "no", "cancelled"}

\* An answer the question did not offer: an option id that the question does not
\* list. The SDK refuses it, so the core stores it as cancelled. The planted
\* defect unoffered_runs stores it as it came.
Unoffered == "unoffered"

\* The planted defect builtin_tool ships one tool that the host never registered.
BuiltinSet == IF Bug = "builtin_tool" THEN {"t2"} ELSE {}

\* Init takes its starting registry and provider set from these two definitions.
\* The planted defect start_provider turns one provider tool on at the start.
InitRegistry == {}
InitProviders == IF Bug = "start_provider" THEN Providers ELSE {}

Available(n) == (n \in registry) \/ (n \in providerOn) \/ (n \in BuiltinSet)

KindOf(n) == IF n = "t1" THEN "file" ELSE IF n = "t2" THEN "process" ELSE "network"

CallBy(n) == IF n \in Providers THEN "hostPower" ELSE "hostTool"

TypeOK ==
    /\ registry \subseteq Names
    /\ providerOn \subseteq Providers
    /\ turnedOn \subseteq Providers
    /\ policy \in {"none", "some"}
    /\ isSdk \in BOOLEAN
    /\ power \in {"on", "off"}
    /\ pending \subseteq Ids
    /\ asked \subseteq Ids
    /\ ran \subseteq Ids
    /\ errored \subseteq Ids
    /\ everAsked \subseteq Ids
    /\ answer \in [Ids -> ({"none"} \cup Answers \cup {Unoffered})]

Init ==
    /\ registry = InitRegistry
    /\ policy = "none"
    /\ isSdk \in BOOLEAN
    /\ providerOn = InitProviders
    /\ turnedOn = InitProviders
    /\ seenProviders = {}
    /\ callName = [i \in Ids |-> "none"]
    /\ nextId = 0
    /\ pending = {}
    /\ unknownCall = {}
    /\ asked = {}
    /\ everAsked = {}
    /\ answer = [i \in Ids |-> "none"]
    /\ ran = {}
    /\ errored = {}
    /\ effects = {}
    /\ power = "on"
    /\ ranAtOff = {}
    /\ startSnap = <<InitRegistry, InitProviders>>

HostRegister(t) ==
    /\ t \in Names
    /\ t \notin registry
    /\ registry' = registry \cup {t}
    /\ UNCHANGED <<policy, isSdk, providerOn, turnedOn, modelVars, resultVars, power, ranAtOff, startSnap>>

HostSetPolicy ==
    /\ policy = "none"
    /\ policy' = "some"
    /\ UNCHANGED <<registry, isSdk, providerOn, turnedOn, modelVars, resultVars, power, ranAtOff, startSnap>>

HostEnableProviderTool(p) ==
    /\ p \in Providers
    /\ p \notin providerOn
    /\ providerOn' = providerOn \cup {p}
    /\ turnedOn' = turnedOn \cup {p}
    /\ UNCHANGED <<registry, policy, isSdk, modelVars, resultVars, power, ranAtOff, startSnap>>

\* The model sees every tool that is available, and no other. The planted
\* defect offer_all also offers every provider tool, on or off.
ModelCalls(name) ==
    /\ power = "on"
    /\ nextId < MaxCalls
    /\ name \in Names \cup Providers
    /\ LET id == nextId + 1 IN
        /\ nextId' = id
        /\ callName' = [callName EXCEPT ![id] = name]
        /\ pending' = pending \cup {id}
        /\ unknownCall' = IF Available(name) THEN unknownCall ELSE unknownCall \cup {id}
        /\ seenProviders' = seenProviders \cup (IF Bug = "offer_all" THEN Providers ELSE providerOn)
    /\ UNCHANGED <<hostVars, asked, everAsked, answer, ran, errored, effects, power, ranAtOff, startSnap>>

\* Decision 4: with no policy, libfx asks the host on every tool call it runs.
\* A turned-on provider tool is not libfx's to ask about: it runs at the provider.
AskHost(c) ==
    /\ c \in pending
    /\ c \notin asked
    /\ answer[c] = "none"
    /\ Mode = "ask"
    /\ policy = "none"
    /\ power = "on"
    /\ c \notin unknownCall
    /\ callName[c] \notin providerOn
    /\ Available(callName[c])
    /\ asked' = asked \cup {c}
    /\ everAsked' = everAsked \cup {c}
    /\ UNCHANGED <<hostVars, modelVars, answer, ran, errored, effects, power, ranAtOff, startSnap>>

\* Decision 24: with no policy, the SDK answers yes. The planted defect
\* sdk_answers_no lets it answer no.
HostAnswers(c, a) ==
    /\ c \in asked
    /\ a \in Answers \cup {Unoffered}
    /\ (Bug # "sdk_answers_no") => ((isSdk /\ policy = "none") => (a = SdkAnswer))
    /\ asked' = asked \ {c}
    /\ answer' = [answer EXCEPT ![c] = IF (a = Unoffered) /\ (Bug # "unoffered_runs") THEN "cancelled" ELSE a]
    /\ UNCHANGED <<hostVars, modelVars, everAsked, ran, errored, effects, power, ranAtOff, startSnap>>

\* A call runs only when the host answered yes, or a policy decides, or today's
\* auto mode routes it to review, or it is a provider tool the host turned on
\* (the provider runs it). The planted defect run_unanswered runs a call
\* the host was asked about and has not answered. The planted defect
\* run_after_off lets a call run after power is off.
\* The planted defect answer_reused: a call libfx never asked about (no answer,
\* not asked now) runs on a yes that another call got, and its own answer
\* becomes that yes.
ReusedYes(c) ==
    /\ Bug = "answer_reused"
    /\ answer[c] = "none"
    /\ c \notin asked
    /\ \E d \in Ids : answer[d] = "yes"

RunTool(c) ==
    /\ c \in pending
    /\ (power = "on" \/ Bug = "run_after_off")
    /\ c \notin unknownCall
    /\ Available(callName[c])
    /\ (policy = "some" \/ answer[c] = "yes" \/ (Mode = "auto" /\ policy = "none")
        \/ callName[c] \in providerOn
        \/ (Bug = "run_unanswered" /\ answer[c] = "none")
        \/ (Bug = "unoffered_runs" /\ answer[c] = Unoffered)
        \/ ReusedYes(c))
    /\ answer' = IF ReusedYes(c) THEN [answer EXCEPT ![c] = "yes"] ELSE answer
    /\ pending' = pending \ {c}
    /\ ran' = ran \cup {c}
    /\ effects' = effects \cup {[kind |-> KindOf(callName[c]), by |-> CallBy(callName[c])]}
    /\ UNCHANGED <<hostVars, seenProviders, callName, nextId, unknownCall, asked, everAsked, errored, power, ranAtOff, startSnap>>

\* A call to a name the host did not make available ends with a tool error.
\* The planted defect no_unknown_error never gives that error. The planted
\* defect own_effect makes libfx write a file when it reports the error.
ToolError(c) ==
    /\ c \in pending
    /\ c \notin asked
    /\ ((c \in unknownCall /\ Bug # "no_unknown_error") \/ (answer[c] \in {"no", "cancelled"}))
    /\ pending' = pending \ {c}
    /\ errored' = errored \cup {c}
    /\ effects' = effects \cup (IF Bug = "own_effect" THEN {[kind |-> "file", by |-> "libfx"]} ELSE {})
    /\ UNCHANGED <<hostVars, seenProviders, callName, nextId, unknownCall, asked, everAsked, answer, ran, power, ranAtOff, startSnap>>

PowerOff ==
    /\ power = "on"
    /\ power' = "off"
    /\ asked' = {}
    /\ ranAtOff' = ran
    /\ UNCHANGED <<hostVars, modelVars, answer, ran, errored, effects, everAsked, startSnap>>

Next ==
    \/ \E t \in Names : HostRegister(t)
    \/ HostSetPolicy
    \/ \E p \in Providers : HostEnableProviderTool(p)
    \/ \E n \in Names \cup Providers : ModelCalls(n)
    \/ \E c \in Ids : AskHost(c)
    \/ \E c \in Ids, a \in Answers \cup {Unoffered} : HostAnswers(c, a)
    \/ \E c \in Ids : RunTool(c)
    \/ \E c \in Ids : ToolError(c)
    \/ PowerOff

\* ToolError is weakly fair, so an unknown call is eventually answered.
Spec == Init /\ [][Next]_vars /\ WF_vars(\E c \in Ids : ToolError(c))

\* 1. The registry is empty and no provider tool is on at the start. startSnap
\* keeps the start values Init set, so the check reads a variable in every state.
EmptyAtStart == startSnap = <<{}, {}>>

\* 2. Every tool that runs was registered by the host, or is a provider tool
\* the host turned on.
OnlyHostTools == \A c \in ran : callName[c] \in (registry \cup turnedOn)

\* 3. With no host policy, every call that runs is a turned-on provider tool, or
\* a call the host was asked about and answered yes. The ask must come first:
\* everAsked records it, so one yes reused for a call libfx never asked about
\* fails here (the planted defect answer_reused).
AskWithoutPolicy ==
    (policy = "none") => (\A c \in ran : (callName[c] \in turnedOn) \/ (c \in everAsked /\ answer[c] = "yes"))

\* 4. When the host is the SDK and the app set no policy, every answer is yes.
SdkAnswersYes == (isSdk /\ policy = "none") => (\A c \in Ids : answer[c] \in {"none", "yes"})

\* 5. A call to a name the host did not make available never runs, and it
\* ends with a tool error. The error is a liveness claim, under the fairness in Spec.
UnregisteredIsToolError ==
    \A c \in Ids : [](c \in unknownCall => (c \notin ran /\ <>(c \in errored)))

\* 6. A provider tool is never offered to the model before the host turned it on.
ProviderToolsOffUntilOn == seenProviders \subseteq turnedOn

\* 7. Every effect was made by a host tool or a host power. libfx makes none.
NoOwnEffects == \A e \in effects : e.by \in {"hostTool", "hostPower"}

\* 8. After PowerOff, no call runs and no ask stays pending. This is an
\* invariant over a history variable, so TLC names the property when it fails.
PowerOffStops == (power = "off") => (ran = ranAtOff /\ asked = {})

====
