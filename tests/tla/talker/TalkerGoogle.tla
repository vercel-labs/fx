----------------------------- MODULE TalkerGoogle -----------------------------
(***************************************************************************)
(* The Fast Talker's requests on the Google route (`src/core/talker/`,      *)
(* `src/gateway/google_gemini.zig`): which endpoint, sign-in, model, and    *)
(* thinking level each request of live steering v2 uses on a Gemini API key *)
(* or a Google AI Ultra plan, while the person signs in again, switches     *)
(* between the two, the model catalog arrives, or the plan's allowance      *)
(* runs out, and how each reply or failure ends it.                         *)
(*                                                                         *)
(* The profile's `fast_talker.google` entry is read at launch, so           *)
(* `settings` is fixed by Init. It names a model ("main" for the main       *)
(* model, here gemini-4-hydrogen, which takes no minimal; "helium",         *)
(* gemini-helium, which takes every level; "lite", gemini-3.5-flash-lite;   *)
(* or "flash", gemini-3.8-flash, which only an API key's live list names)   *)
(* and an effort ("lowest" when unset, a level, or "auto"). Every profile   *)
(* also holds a `fast_talker.gateway` entry, which a steer on Google must   *)
(* never read.                                                              *)
(*                                                                         *)
(* Google's adapter fixes in code which thinking levels each model takes    *)
(* (`google_gemini_models.thinkingLevel`): the table's levels, and none for *)
(* a model outside the table. Before it sends, it refuses a level the model *)
(* does not take, a model the plan does not serve, and, while the plan's    *)
(* monthly allowance is paused, any plan request. A refusal sends nothing   *)
(* and ends the attempt as unavailable, so live steering shows one notice   *)
(* and posts the message once.                                              *)
(*                                                                         *)
(* Design picks where the route learns the levels of the Talker model:      *)
(*   "catalog"  the provider's model catalog only, as on Codex and Grok:   *)
(*              before it answers, the levels are unread.                  *)
(*   "wait"     the catalog, but a steer waits until it answers.           *)
(*   "table"    the levels the adapter fixes in code, known at once.       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    N,          \* inputs
    MaxToken,   \* sign-ins each route can move through
    Entries,    \* the fast_talker.google entries a profile can hold
    Switches,   \* TRUE: the person can switch between API key and plan
    Design,     \* "catalog", "wait", or "table"
    Bug         \* the planted defect, or "none"

Inputs == 1..N
Routes == {"key", "plan"}
Other(r) == IF r = "key" THEN "plan" ELSE "key"
Models == {"main", "helium", "lite", "flash"}
Levels == {"minimal", "low", "medium", "high", "xhigh"}
Rank(e) == CASE e = "minimal" -> 1 [] e = "low" -> 2 [] e = "medium" -> 3
             [] e = "high" -> 4 [] e = "xhigh" -> 5
\* The main agent's own effort, which the Talker never inherits.
MainEffort == "high"
EffortChoices == {"lowest", "minimal", "low", "high", "auto"}
Entry == [model : Models, effort : EffortChoices]
\* The profile's AI Gateway entry, beside the Google one.
GatewayEntry == [model |-> "flash", effort |-> "high"]

\* The levels Google's table documents for each model, which the adapter
\* takes: Hydrogen has no minimal, Helium and Flash-Lite have, and a model
\* outside the table takes none.
Accepts(m) == CASE m = "main" -> {"low", "medium", "high", "xhigh"}
                [] m = "helium" -> Levels
                [] m = "lite" -> {"minimal", "low", "medium", "high"}
                [] m = "flash" -> {}
\* The models each route serves: the plan only the table's.
Serves(r) == IF r = "plan" THEN {"main", "helium", "lite"} ELSE Models
\* What each route's catalog lists once it answers: an API key's live list,
\* or the plan's table.
Listed(r) == Serves(r)

Lowest(S) == CHOOSE e \in S : \A f \in S : Rank(e) <= Rank(f)

\* Entry sets for the configs' `Entries <- ...`.
AllEntries == Entry
UnsetEntries == {[model |-> "main", effort |-> "lowest"]}
\* The provider cases: no entry, Helium, Flash-Lite, a model with no levels, an
\* unsupported named level, a supported one, and auto.
CaseEntries == {[model |-> "main", effort |-> "lowest"], [model |-> "helium", effort |-> "lowest"],
                [model |-> "lite", effort |-> "lowest"],
                [model |-> "flash", effort |-> "low"], [model |-> "main", effort |-> "minimal"],
                [model |-> "lite", effort |-> "high"], [model |-> "main", effort |-> "auto"]}
\* An unsupported named level: the fixed minimal of the bug report.
NamedEntries == {[model |-> "main", effort |-> "minimal"]}
\* Small sets for the driver's graphs (tests/tla/drivers/talker/google.ts).
DriverDefaultEntries == {[model |-> "main", effort |-> "lowest"], [model |-> "helium", effort |-> "lowest"],
                         [model |-> "lite", effort |-> "lowest"]}
DriverNamedEntries == {[model |-> "main", effort |-> "minimal"], [model |-> "flash", effort |-> "low"], [model |-> "main", effort |-> "auto"]}

NoRequest == [dest |-> "none", token |-> 0, model |-> "none", effort |-> "none"]
Requests == {NoRequest} \cup
    [dest : Routes \cup {"gateway"}, token : 1..MaxToken, model : Models, effort : Levels \cup {"omit"}]
NoStart == [route |-> "none", token |-> 0, catalog |-> "none", paused |-> FALSE]
Starts == {NoStart} \cup [route : Routes, token : 1..MaxToken, catalog : {"unread", "ready"}, paused : BOOLEAN]
Kinds == {"status", "clarify", "malformed", "unavailable", "expired", "quota"}
Reasons == {"none", "status", "clarify", "malformed", "unavailable"}

VARIABLES
    route,      \* the active Google sign-in: "key" or "plan"
    token,      \* each route's sign-in
    signins,    \* the sign-ins the person made on each route
    catalog,    \* each route's model catalog: "unread" or "ready"
    paused,     \* the plan's monthly allowance is used up
    settings,   \* the fast_talker.google entry
    attempt,    \* each input's attempt: "idle", "running", or "ended"
    start,      \* the sign-in and catalog active when the input asked
    sent,       \* the request the attempt sent
    wires,      \* how many requests the attempt sent
    refusal,    \* why the adapter sent nothing: "none", "effort", "plan", "paused"
    settled,    \* what Google answered: "none" or a kind
    reason,     \* the outcome live steering got
    events      \* events live steering got for the input

vars == <<route, token, signins, catalog, paused, settings, attempt, start, sent,
          wires, refusal, settled, reason, events>>

Init ==
    /\ route = "key"
    /\ token = [r \in Routes |-> 1]
    /\ signins = [r \in Routes |-> 0]
    /\ catalog = [r \in Routes |-> "unread"]
    /\ paused = FALSE
    /\ settings \in Entries
    /\ attempt = [i \in Inputs |-> "idle"]
    /\ start = [i \in Inputs |-> NoStart]
    /\ sent = [i \in Inputs |-> NoRequest]
    /\ wires = [i \in Inputs |-> 0]
    /\ refusal = [i \in Inputs |-> "none"]
    /\ settled = [i \in Inputs |-> "none"]
    /\ reason = [i \in Inputs |-> "none"]
    /\ events = [i \in Inputs |-> 0]

-----------------------------------------------------------------------------
(* The route: `route.zig` over `fast_talker.resolve`.                      *)

\* A steer on Google reads only the Google entry.
EntryOf == IF Bug = "foreign-entry" THEN GatewayEntry ELSE settings

\* Whether fx knows the levels of model m on route r with catalog c.
Known(c, r, m) == IF Design = "table" THEN TRUE ELSE c = "ready" /\ m \in Listed(r)

\* The default: the lowest level the model takes by rank, or none at all.
DefaultEffort(c, r, m) ==
    IF Known(c, r, m) /\ Accepts(m) # {} THEN Lowest(Accepts(m)) ELSE "omit"

EffortFor(c, r, e) ==
    LET m == e.model IN
    CASE e.effort = "lowest" ->
            CASE Bug = "inherits-main-effort" -> MainEffort
              [] Bug = "fixed-minimal" -> "minimal"
              [] OTHER -> DefaultEffort(c, r, m)
      [] e.effort = "auto" -> IF Bug = "auto-lowest" THEN DefaultEffort(c, r, m) ELSE "omit"
      [] OTHER ->
            IF ~Known(c, r, m) THEN e.effort
            ELSE IF e.effort \in Accepts(m) \/ Bug = "named-unchecked" THEN e.effort
            ELSE DefaultEffort(c, r, m)

\* Why the adapter refuses before it sends, in the order it checks.
RefusalFor(r, m, f) ==
    CASE f # "omit" /\ f \notin Accepts(m) -> "effort"
      [] r = "plan" /\ m \notin Serves(r) /\ Bug # "plan-sends-unserved" -> "plan"
      [] r = "plan" /\ paused /\ Bug # "paused-sends" -> "paused"
      [] OTHER -> "none"

\* Where a request goes.
DestFor(r) ==
    CASE Bug = "gateway-route" -> "gateway"
      [] Bug = "key-endpoint" -> "key"
      [] OTHER -> r

-----------------------------------------------------------------------------
(* Input i asks: its route resolves on the active sign-in, and the adapter *)
(* sends the request or refuses it at once.                                *)
Ask(i) ==
    /\ attempt[i] = "idle"
    /\ Design = "wait" => catalog[route] = "ready"
    /\ Bug = "waits" => catalog[route] = "ready"
    /\ LET r == route
           c == catalog[r]
           e == EntryOf
           f == EffortFor(c, r, e)
           why == RefusalFor(r, e.model, f)
       IN /\ start' = [start EXCEPT ![i] = [route |-> r, token |-> token[r], catalog |-> c, paused |-> paused]]
          /\ refusal' = [refusal EXCEPT ![i] = why]
          /\ IF why # "none"
             THEN /\ attempt' = [attempt EXCEPT ![i] = "ended"]
                  /\ reason' = [reason EXCEPT ![i] = "unavailable"]
                  /\ events' = [events EXCEPT ![i] = 1]
                  /\ UNCHANGED <<sent, wires>>
             ELSE /\ attempt' = [attempt EXCEPT ![i] = "running"]
                  /\ sent' = [sent EXCEPT ![i] =
                        [dest |-> DestFor(r), token |-> token[r], model |-> e.model, effort |-> f]]
                  /\ wires' = [wires EXCEPT ![i] = 1]
                  /\ UNCHANGED <<reason, events>>
    /\ UNCHANGED <<route, token, signins, catalog, paused, settings, settled>>

\* What live steering gets for each answer.
ReasonFor(kind) ==
    CASE kind = "status" -> "status"
      [] kind = "clarify" -> IF Bug = "clarify-malformed" THEN "malformed" ELSE "clarify"
      [] kind = "malformed" -> "malformed"
      [] OTHER -> "unavailable"

(* Google answers input i's request with `kind`: a status reply, an         *)
(* ask_user_question call, text that is no reply, a 503, a 401, or the      *)
(* allowance's 429. A failure is never sent again, and no answer changes a  *)
(* sign-in. On the plan, the allowance's 429 pauses it for every request,  *)
(* and any 200 ends the pause, since Google checks the allowance before it *)
(* answers 200 (`google_plan_pause.zig`).                                  *)
Settle(i, kind) ==
    /\ attempt[i] = "running"
    /\ attempt' = [attempt EXCEPT ![i] = "ended"]
    /\ settled' = [settled EXCEPT ![i] = kind]
    /\ reason' = [reason EXCEPT ![i] = ReasonFor(kind)]
    /\ events' = [events EXCEPT ![i] = @ + 1]
    /\ wires' = [wires EXCEPT ![i] = IF Bug = "resend" /\ ReasonFor(kind) = "unavailable" THEN 2 ELSE 1]
    /\ paused' = CASE start[i].route # "plan" -> paused
                   [] kind = "quota" -> TRUE
                   [] kind \in {"status", "clarify", "malformed"} -> FALSE
                   [] OTHER -> paused
    /\ token' = IF Bug = "refresh" /\ kind = "expired"
                THEN [token EXCEPT ![start[i].route] = IF @ < MaxToken THEN @ + 1 ELSE @]
                ELSE token
    /\ UNCHANGED <<route, signins, catalog, settings, start, sent, refusal>>

(* Route r's sign-in changes: a token refresh or another key or account,   *)
(* done by the host, never by a Talker request.                            *)
SignIn(r) ==
    /\ token[r] < MaxToken
    /\ token' = [token EXCEPT ![r] = @ + 1]
    /\ signins' = [signins EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<route, catalog, paused, settings, attempt, start, sent, wires, refusal, settled, reason, events>>

(* The person switches between the API key and the plan. *)
Switch ==
    /\ Switches
    /\ route' = Other(route)
    /\ UNCHANGED <<token, signins, catalog, paused, settings, attempt, start, sent, wires, refusal, settled, reason, events>>

(* Route r's model catalog answers. *)
Arrive(r) ==
    /\ catalog[r] = "unread"
    /\ catalog' = [catalog EXCEPT ![r] = "ready"]
    /\ UNCHANGED <<route, token, signins, paused, settings, attempt, start, sent, wires, refusal, settled, reason, events>>

Next ==
    \/ \E i \in Inputs : Ask(i)
    \/ \E i \in Inputs, kind \in Kinds : Settle(i, kind)
    \/ \E r \in Routes : SignIn(r) \/ Arrive(r)
    \/ Switch

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK ==
    /\ route \in Routes
    /\ token \in [Routes -> 1..MaxToken]
    /\ signins \in [Routes -> 0..MaxToken]
    /\ catalog \in [Routes -> {"unread", "ready"}]
    /\ paused \in BOOLEAN
    /\ settings \in Entry
    /\ attempt \in [Inputs -> {"idle", "running", "ended"}]
    /\ start \in [Inputs -> Starts]
    /\ sent \in [Inputs -> Requests]
    /\ wires \in [Inputs -> 0..2]
    /\ refusal \in [Inputs -> {"none", "effort", "plan", "paused"}]
    /\ settled \in [Inputs -> {"none"} \cup Kinds]
    /\ reason \in [Inputs -> Reasons]
    /\ events \in [Inputs -> 0..2]

Sent(i) == sent[i] # NoRequest
Asked(i) == settings

(* A request goes to the endpoint of the sign-in active when it started:   *)
(* the API key's or the plan's, never AI Gateway's.                        *)
OnRoute == \A i \in Inputs : Sent(i) => sent[i].dest = start[i].route

(* A request carries the sign-in active when it started.                   *)
TokenAtStart == \A i \in Inputs : Sent(i) => sent[i].token = start[i].token

(* Only the person's sign-ins change a token: no Talker request refreshes  *)
(* or replaces one.                                                        *)
TokensBySignIn == \A r \in Routes : token[r] = 1 + signins[r]

(* A request names the Google entry's model, or the main model.            *)
ModelRule == \A i \in Inputs : Sent(i) => sent[i].model = Asked(i).model

(* Unset, the effort is the lowest level the model takes, at once: low on  *)
(* Hydrogen, minimal on Helium and Flash-Lite, none on one with no levels, *)
(* whether or not the catalog has answered. Never the main agent's.        *)
LowestAtOnce ==
    \A i \in Inputs : Sent(i) /\ Asked(i).effort = "lowest" =>
        sent[i].effort = IF Accepts(sent[i].model) = {} THEN "omit" ELSE Lowest(Accepts(sent[i].model))

(* `auto` sends no level, so Google picks the model's own.                 *)
AutoOmits == \A i \in Inputs : Sent(i) /\ Asked(i).effort = "auto" => sent[i].effort = "omit"

(* A named level the model takes is sent as named.                         *)
NamedHonored ==
    \A i \in Inputs : Sent(i) /\ Asked(i).effort \in Accepts(sent[i].model) => sent[i].effort = Asked(i).effort

(* No steer fails because of the level fx chose: a level the model does    *)
(* not take is never asked for.                                            *)
NoEffortRefusal == \A i \in Inputs : refusal[i] # "effort"

(* A model the plan does not serve, and any plan request while its         *)
(* allowance is paused, sends nothing.                                     *)
PlanServesOnly ==
    \A i \in Inputs : start[i].route = "plan" /\ Asked(i).model \notin Serves("plan") => ~Sent(i)
PausedSendsNothing == \A i \in Inputs : start[i].route = "plan" /\ start[i].paused => ~Sent(i)

(* A refusal ends the attempt as unavailable with one event: one notice    *)
(* and one post.                                                           *)
RefusalFallsBack ==
    \A i \in Inputs : refusal[i] # "none" => ~Sent(i) /\ reason[i] = "unavailable" /\ events[i] = 1

(* Each attempt sends at most one request, and each input gets at most one *)
(* event.                                                                  *)
OneWire == \A i \in Inputs : wires[i] <= 1
OneEvent == \A i \in Inputs : events[i] <= 1

(* An ask_user_question call asks the person; text that is no reply is     *)
(* malformed; a status reply is a status.                                  *)
Translated ==
    \A i \in Inputs : settled[i] \in {"status", "clarify", "malformed"} => reason[i] = settled[i]

(* A steer never waits for the catalog.                                    *)
NeverWaits == \A i \in Inputs : attempt[i] = "idle" => ENABLED Ask(i)

=============================================================================
