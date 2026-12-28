----------------------------- MODULE TalkerCustom -----------------------------
(***************************************************************************)
(* The Fast Talker's requests on a custom connection (`src/core/talker/`,   *)
(* `src/gateway/chat_completions.zig`, `configured_transport.zig`): which   *)
(* endpoint, credential, model, and effort fields each request of live      *)
(* steering v2 uses on a connection named in `~/.fx/settings.json`, while   *)
(* the person edits that connection, its model catalog arrives, and the     *)
(* main agent sends its own requests, and how each reply or failure ends    *)
(* it.                                                                      *)
(*                                                                         *)
(* The profile's `fast_talker.local` entry is read at launch, so `settings` *)
(* is fixed by Init, as are the connection's protocol and its fetch_models  *)
(* setting. The entry names a model and an effort ("lowest" when unset, a   *)
(* level, or "auto"). Every profile also holds a `fast_talker.gateway`      *)
(* entry, which a steer on the custom connection must never read.           *)
(*                                                                         *)
(* The connection declares, in its settings, the effort levels of each of   *)
(* its models and the request fields each level sends: "main" declares      *)
(* high and low, in that order; "unranked" declares fast and deep, names no *)
(* effort ladder ranks; "plain" declares no level; "other" is a model the   *)
(* settings do not declare, which the server may still serve. The adapter  *)
(* sends a level only through its declared fields, so before it sends it   *)
(* refuses a request that names a level the model does not declare.        *)
(*                                                                         *)
(* The session holds the connection's binding (its protocol, base_url, and  *)
(* auth) from launch: `Session`. The person can edit the binding in the     *)
(* settings file while fx runs, and change it back:                         *)
(* `disk`. fx keeps sending main requests to the binding it launched with   *)
(* only until its next credential preparation, which refuses a changed one  *)
(* (`tests/tla/configured_provider/ConfiguredResume.tla`); that check is    *)
(* outside this model, so the main agent sends here only while the binding  *)
(* is unchanged.                                                            *)
(*                                                                         *)
(* Design picks where the route learns the levels of the Talker model:      *)
(*   "catalog"   the connection's model catalog only: before it answers,   *)
(*               and for a model it does not list, the levels are unread.  *)
(*   "wait"      the catalog, but a steer waits until it answers.          *)
(*   "declared"  the levels the connection's settings declare, at once.    *)
(* Recheck: the attempt rechecks the binding in the settings file before   *)
(* it sends, and sends nothing when it changed.                            *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    N,          \* inputs
    Entries,    \* the fast_talker.local entries a profile can hold
    Fetches,    \* the fetch_models settings a connection can have
    Protocols,  \* the protocols a connection can speak
    Design,     \* "catalog", "wait", or "declared"
    Recheck,    \* TRUE: the attempt rechecks the binding before it sends
    Bug         \* the planted defect, or "none"

Inputs == 1..N
\* The binding the session holds, from launch.
Session == "b1"
Bindings == {"b1", "b2"}
Other(b) == IF b = "b1" THEN "b2" ELSE "b1"
Models == {"main", "unranked", "plain", "other"}
Declared(m) == CASE m = "main" -> {"high", "low"}
                 [] m = "unranked" -> {"fast", "deep"}
                 [] OTHER -> {}
\* Levels on the effort ladder, which has an order; fast and deep are not on it.
Ranked == {"low", "high"}
Rank(e) == IF e = "low" THEN 1 ELSE 2
\* The main agent's own effort, which the Talker never inherits.
MainEffort == "high"
Levels == {"low", "high", "fast", "deep", "xhigh"}
EffortChoices == {"lowest", "low", "high", "fast", "xhigh", "auto"}
Entry == [model : Models, effort : EffortChoices]
\* The profile's AI Gateway entry, beside the custom connection's.
GatewayEntry == [model |-> "other", effort |-> "high"]
\* The models the connection's catalog lists once it answers: the declared
\* ones, and with fetch_models the server's too.
Listed(fetch) == IF fetch THEN Models ELSE Models \ {"other"}
Paths == {"/chat/completions", "/responses", "/messages"}
PathOf(p) == CASE p = "chat" -> "/chat/completions"
               [] p = "responses" -> "/responses"
               [] OTHER -> "/messages"

Lowest(S) == CHOOSE e \in S : \A f \in S : Rank(e) <= Rank(f)
\* The default level of a model that declares S: its lowest ranked level, or
\* none at all when it declares no ranked one.
DefaultOf(S) == IF S \cap Ranked = {} THEN "omit" ELSE Lowest(S \cap Ranked)

\* Entry sets for the configs' `Entries <- ...`.
AllEntries == Entry
UnsetEntries == {[model |-> "main", effort |-> "lowest"]}
\* The provider cases: no entry, unranked levels with and without an
\* explicit fast, a level no model declares, auto, a model with no level, and
\* a model the settings do not declare.
CaseEntries == {[model |-> "main", effort |-> "lowest"], [model |-> "unranked", effort |-> "lowest"],
                [model |-> "unranked", effort |-> "fast"], [model |-> "main", effort |-> "xhigh"],
                [model |-> "main", effort |-> "auto"], [model |-> "plain", effort |-> "low"],
                [model |-> "other", effort |-> "high"]}
\* A level the Talker model does not declare.
NamedEntries == {[model |-> "main", effort |-> "xhigh"]}
\* An entry whose model declares only unranked levels.
UnrankedEntries == {[model |-> "unranked", effort |-> "lowest"]}
\* Small sets for the driver's graphs (tests/tla/drivers/talker/custom.ts).
DriverDefaultEntries == {[model |-> "main", effort |-> "lowest"], [model |-> "unranked", effort |-> "lowest"]}
DriverNamedEntries == {[model |-> "unranked", effort |-> "fast"], [model |-> "main", effort |-> "xhigh"],
                       [model |-> "main", effort |-> "auto"], [model |-> "other", effort |-> "high"]}

NoRequest == [dest |-> "none", path |-> "none", auth |-> "none", model |-> "none", effort |-> "none"]
Requests == {NoRequest} \cup
    [dest : Bindings \cup {"gateway"}, path : Paths, auth : {"kept", "dropped"}, model : Models, effort : Levels \cup {"omit"}]
NoStart == [disk |-> "none", catalog |-> "none"]
Starts == {NoStart} \cup [disk : Bindings, catalog : {"unread", "ready"}]
Kinds == {"status", "clarify", "malformed", "failed"}
Reasons == {"none", "status", "clarify", "malformed", "unavailable"}

VARIABLES
    disk,       \* the connection's binding as the settings file holds it now
    catalog,    \* the connection's model catalog: "unread" or "ready"
    probes,     \* model list requests (GET /models) the server got
    settings,   \* the fast_talker.local entry
    fetch,      \* the connection's fetch_models setting
    protocol,   \* the connection's protocol: "chat", "responses", "messages"
    mainSent,   \* the effort the main agent's last request sent, or "none"
    attempt,    \* each input's attempt: "idle", "running", or "ended"
    start,      \* the binding and catalog when the input asked
    sent,       \* the request the attempt sent
    wires,      \* how many requests the attempt sent
    refusal,    \* why nothing was sent: "none", "binding", or "effort"
    settled,    \* what the server answered: "none" or a kind
    reason,     \* the outcome live steering got
    events      \* events live steering got for the input

vars == <<disk, catalog, probes, settings, fetch, protocol, mainSent, attempt, start,
          sent, wires, refusal, settled, reason, events>>

Init ==
    /\ disk = Session
    /\ catalog = "unread"
    /\ probes = 0
    /\ settings \in Entries
    /\ fetch \in Fetches
    /\ protocol \in Protocols
    /\ mainSent = "none"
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

\* A steer on the custom connection reads only that connection's entry.
EntryOf == IF Bug = "foreign-entry" THEN GatewayEntry ELSE settings

\* Whether fx knows the levels of model m with catalog c.
Known(c, m) == IF Design = "declared" THEN TRUE ELSE c = "ready" /\ m \in Listed(fetch)

\* The default: the lowest ranked level the model declares, or none at all.
DefaultEffort(c, m) ==
    CASE ~Known(c, m) -> "omit"
      \* The defect: the first level the settings name, by key order.
      [] Bug = "first-declared" /\ Declared(m) # {} ->
            IF m = "main" THEN "high" ELSE "fast"
      [] OTHER -> DefaultOf(Declared(m))

EffortFor(c, e) ==
    LET m == e.model IN
    CASE e.effort = "lowest" ->
            IF Bug = "inherits-main-effort" THEN MainEffort ELSE DefaultEffort(c, m)
      [] e.effort = "auto" -> IF Bug = "auto-lowest" THEN DefaultEffort(c, m) ELSE "omit"
      [] OTHER ->
            IF ~Known(c, m) THEN e.effort
            ELSE IF e.effort \in Declared(m) \/ Bug = "named-unchecked" THEN e.effort
            ELSE DefaultEffort(c, m)

\* Why the attempt sends nothing, in the order it checks: the binding in the
\* settings file, then the adapter's check of the level.
RefusalFor(f, m) ==
    CASE Recheck /\ disk # Session -> "binding"
      [] f # "omit" /\ f \notin Declared(m) -> "effort"
      [] OTHER -> "none"

\* Where a request goes: the endpoint the session is bound to.
DestFor == IF Bug = "other-endpoint" THEN "gateway" ELSE Session
\* The connection's key and its extra headers.
AuthFor == IF Bug = "drops-header" THEN "dropped" ELSE "kept"

-----------------------------------------------------------------------------
(* Input i asks: its route resolves at once, and the attempt sends the     *)
(* request or ends without one.                                            *)
Ask(i) ==
    /\ attempt[i] = "idle"
    /\ Design = "wait" => catalog = "ready"
    /\ LET c == catalog
           e == EntryOf
           f == EffortFor(c, e)
           why == RefusalFor(f, e.model)
           silent == Bug = "changed-silent" /\ why = "binding"
       IN /\ start' = [start EXCEPT ![i] = [disk |-> disk, catalog |-> c]]
          /\ refusal' = [refusal EXCEPT ![i] = why]
          \* The defect: the route asks the server for its models to learn
          \* the levels.
          /\ probes' = IF Bug = "talker-probes" THEN probes + 1 ELSE probes
          /\ IF why # "none"
             THEN /\ attempt' = [attempt EXCEPT ![i] = "ended"]
                  /\ reason' = [reason EXCEPT ![i] = IF silent THEN "none" ELSE "unavailable"]
                  /\ events' = [events EXCEPT ![i] = IF silent THEN 0 ELSE 1]
                  /\ UNCHANGED <<sent, wires>>
             ELSE /\ attempt' = [attempt EXCEPT ![i] = "running"]
                  /\ sent' = [sent EXCEPT ![i] = [dest |-> DestFor, path |-> PathOf(protocol),
                                                  auth |-> AuthFor, model |-> e.model, effort |-> f]]
                  /\ wires' = [wires EXCEPT ![i] = 1]
                  /\ UNCHANGED <<reason, events>>
    /\ UNCHANGED <<disk, catalog, settings, fetch, protocol, mainSent, settled>>

\* What live steering gets for each answer.
ReasonFor(kind) ==
    CASE kind = "status" -> "status"
      [] kind = "clarify" -> IF Bug = "clarify-malformed" THEN "malformed" ELSE "clarify"
      [] kind = "malformed" -> "malformed"
      [] OTHER -> "unavailable"

(* The server answers input i's request with `kind`: a status reply, an     *)
(* ask_user_question call, text that is no reply, or a refusal of the      *)
(* selected model, such as a 404. A failure is never sent again, to this    *)
(* endpoint or any other.                                                  *)
Settle(i, kind) ==
    /\ attempt[i] = "running"
    /\ attempt' = [attempt EXCEPT ![i] = "ended"]
    /\ settled' = [settled EXCEPT ![i] = kind]
    /\ reason' = [reason EXCEPT ![i] = ReasonFor(kind)]
    /\ events' = [events EXCEPT ![i] = @ + 1]
    /\ wires' = [wires EXCEPT ![i] = IF Bug = "resend" /\ kind = "failed" THEN 2 ELSE 1]
    /\ UNCHANGED <<disk, catalog, probes, settings, fetch, protocol, mainSent, start, sent, refusal>>

(* The person edits the connection's binding in the settings file, or      *)
(* changes it back.                                                        *)
Edit ==
    /\ disk' = Other(disk)
    /\ UNCHANGED <<catalog, probes, settings, fetch, protocol, mainSent, attempt, start, sent,
                   wires, refusal, settled, reason, events>>

(* The connection's model catalog answers: the declared models, and with    *)
(* fetch_models the server's list, which takes one request.                *)
Arrive ==
    /\ catalog = "unread"
    /\ catalog' = "ready"
    /\ probes' = IF fetch THEN probes + 1 ELSE probes
    /\ UNCHANGED <<disk, settings, fetch, protocol, mainSent, attempt, start, sent, wires,
                   refusal, settled, reason, events>>

(* The main agent sends a request at its own effort.                       *)
LastTalkerEffort ==
    IF \E i \in Inputs : sent[i] # NoRequest
    THEN sent[CHOOSE i \in Inputs : sent[i] # NoRequest].effort
    ELSE MainEffort
Main ==
    /\ disk = Session
    /\ mainSent' = IF Bug = "main-takes-talker" THEN LastTalkerEffort ELSE MainEffort
    /\ UNCHANGED <<disk, catalog, probes, settings, fetch, protocol, attempt, start, sent, wires,
                   refusal, settled, reason, events>>

Next ==
    \/ \E i \in Inputs : Ask(i)
    \/ \E i \in Inputs, kind \in Kinds : Settle(i, kind)
    \/ Edit
    \/ Arrive
    \/ Main

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK ==
    /\ disk \in Bindings
    /\ catalog \in {"unread", "ready"}
    /\ probes \in 0..(N + 1)
    /\ settings \in Entry
    /\ fetch \in BOOLEAN
    /\ protocol \in {"chat", "responses", "messages"}
    /\ mainSent \in Levels \cup {"none", "omit"}
    /\ attempt \in [Inputs -> {"idle", "running", "ended"}]
    /\ start \in [Inputs -> Starts]
    /\ sent \in [Inputs -> Requests]
    /\ wires \in [Inputs -> 0..2]
    /\ refusal \in [Inputs -> {"none", "binding", "effort"}]
    /\ settled \in [Inputs -> {"none"} \cup Kinds]
    /\ reason \in [Inputs -> Reasons]
    /\ events \in [Inputs -> 0..2]

Sent(i) == sent[i] # NoRequest

(* A request goes to the endpoint the session is bound to, at its          *)
(* protocol's path: never to AI Gateway or another connection.             *)
OnBinding == \A i \in Inputs : Sent(i) => sent[i].dest = Session /\ sent[i].path = PathOf(protocol)

(* No request goes out while the settings file binds the connection's name *)
(* to another endpoint, protocol, or auth than the session's.              *)
BindingAtSend == \A i \in Inputs : Sent(i) => start[i].disk = Session

(* A request carries the connection's key and its extra headers.           *)
CredentialsKept == \A i \in Inputs : Sent(i) => sent[i].auth = "kept"

(* A request names the connection's own entry model, or the main model.    *)
ModelRule == \A i \in Inputs : Sent(i) => sent[i].model = settings.model

(* Unset, the effort is the lowest ranked level the Talker model declares, *)
(* at once, whether or not the catalog has answered, and none at all when  *)
(* it declares no ranked level. Never the main agent's.                    *)
LowestAtOnce ==
    \A i \in Inputs : Sent(i) /\ settings.effort = "lowest" =>
        sent[i].effort = DefaultOf(Declared(sent[i].model))

(* Levels no ladder ranks are never ranked by the order the settings name  *)
(* them in: unset, such a model gets no effort.                            *)
UnrankedOmits ==
    \A i \in Inputs : Sent(i) /\ settings.effort = "lowest" /\ Declared(sent[i].model) \cap Ranked = {} =>
        sent[i].effort = "omit"

(* A level the Talker model declares, unranked fast included, is sent as   *)
(* named, through its declared fields.                                     *)
NamedHonored ==
    \A i \in Inputs : Sent(i) /\ settings.effort \in Declared(sent[i].model) => sent[i].effort = settings.effort

(* `auto` sends no level.                                                  *)
AutoOmits == \A i \in Inputs : Sent(i) /\ settings.effort = "auto" => sent[i].effort = "omit"

(* No steer fails because of the level fx chose: a level the Talker model  *)
(* does not declare is never asked for.                                    *)
NoEffortRefusal == \A i \in Inputs : refusal[i] # "effort"

(* A request that goes nowhere ends as unavailable with one event: one     *)
(* notice and one post of the original message.                            *)
RefusalFallsBack ==
    \A i \in Inputs : refusal[i] # "none" => ~Sent(i) /\ reason[i] = "unavailable" /\ events[i] = 1

(* With fetch_models off, nobody asks the server for its model list; the   *)
(* Talker never does.                                                      *)
NoDiscoveryWhenOff == ~fetch => probes = 0

(* Each attempt sends at most one request, and each input gets at most one *)
(* event.                                                                  *)
OneWire == \A i \in Inputs : wires[i] <= 1
OneEvent == \A i \in Inputs : events[i] <= 1

(* An ask_user_question call asks the person; text that is no reply is     *)
(* malformed; a status reply is a status.                                  *)
Translated ==
    \A i \in Inputs : settled[i] \in {"status", "clarify", "malformed"} => reason[i] = settled[i]

(* The main agent's requests keep its own effort.                          *)
MainKeepsOwn == mainSent \in {"none", MainEffort}

(* A steer never waits for the catalog.                                    *)
NeverWaits == \A i \in Inputs : attempt[i] = "idle" => ENABLED Ask(i)

=============================================================================
