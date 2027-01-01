--------------------------- MODULE TalkerConnection ---------------------------
(***************************************************************************)
(* The Fast Talker's requests on a Codex or Grok connection                 *)
(* (`src/core/talker/route.zig`, `src/core/talker/talker.zig`): which       *)
(* endpoint, account, model, and effort each request of live steering v2    *)
(* uses while the person signs in again, switches provider, or the model    *)
(* catalog arrives, and how a timeout or a cancel ends it, while the main   *)
(* agent's own stream goes on.                                              *)
(*                                                                         *)
(* The profile's `fast_talker` map holds one entry for each provider, read  *)
(* at launch, so `settings` is fixed by Init. An entry names a model        *)
(* ("main" for the main model, "mini", or "gone", a model no catalog lists) *)
(* and an effort ("lowest" when unset, a level, or "auto").                 *)
(*                                                                         *)
(* Each input asks once. Its route, resolved on the connection active at    *)
(* that moment, either falls back (no request: a notice and a post, as      *)
(* `TalkerAttempts.tla` models) or sends one request. A running request     *)
(* settles once: a reply, its deadline (timeout), or an HTTP failure. The   *)
(* host can cancel it first; a cancelled attempt tells live steering        *)
(* nothing. Signing in again (an account switch or a token refresh), a      *)
(* provider switch, and the catalog's arrival can happen at any time.       *)
(*                                                                         *)
(* Design picks how a request learns its connection:                        *)
(*   "current"  `Attempts` keeps the connection it was created with.        *)
(*   "a"        the host recreates `Attempts` on every change, which        *)
(*              cancels the requests in flight and fails their inputs.      *)
(*   "b"        each ask carries the connection active when it starts.      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    N,           \* inputs
    MaxAccount,  \* sign-ins each provider can move through
    Entries,     \* the fast_talker entries a profile can hold for one provider
    Switches,    \* TRUE: the person can switch provider
    Design,      \* "current", "a", or "b"
    Bug          \* the planted defect, or "none"

Inputs == 1..N
Providers == {"codex", "grok"}
Other(p) == IF p = "codex" THEN "grok" ELSE "codex"
Models == {"main", "mini", "gone"}
Levels == {"none", "minimal", "low", "medium", "high"}
Rank(e) == CASE e = "none" -> 0 [] e = "minimal" -> 1 [] e = "low" -> 2
             [] e = "medium" -> 3 [] e = "high" -> 4
\* The main agent's own effort, which the Talker never inherits.
MainEffort == "high"
EffortChoices == {"lowest", "low", "high", "auto"}
Entry == [model : Models, effort : EffortChoices]

\* What each provider's catalog lists once it answers; "gone" is in neither.
Listed == {"main", "mini"}
LevelsOf(p, m) ==
    CASE p = "codex" /\ m = "main" -> {"low", "high"}
      [] p = "codex" /\ m = "mini" -> {"none", "low"}
      [] p = "grok" /\ m = "main" -> {}
      [] p = "grok" /\ m = "mini" -> {"low", "high"}
\* Codex's catalog lists every model the account can use; Grok's does not.
Authoritative(p) == p = "codex"

Lowest(S) == CHOOSE e \in S : \A f \in S : Rank(e) <= Rank(f)

\* Entry sets for the configs' `Entries <- ...`.
AllEntries == Entry
\* No entry: the main model at its lowest level.
UnsetEntries == {[model |-> "main", effort |-> "lowest"]}
\* The provider cases: no entry, model only, effort only, both, auto, and a
\* model the account cannot use.
CaseEntries == {[model |-> "main", effort |-> "lowest"], [model |-> "mini", effort |-> "lowest"], [model |-> "main", effort |-> "low"],
                [model |-> "mini", effort |-> "high"], [model |-> "main", effort |-> "auto"],
                [model |-> "gone", effort |-> "low"]}
\* Small sets for the driver's graphs (tests/tla/drivers/talker/connection.ts).
DriverModelEntries == {[model |-> "main", effort |-> "lowest"], [model |-> "mini", effort |-> "high"]}
DriverEffortEntries == {[model |-> "main", effort |-> "low"], [model |-> "main", effort |-> "auto"]}
DriverGoneEntries == {[model |-> "gone", effort |-> "low"], [model |-> "mini", effort |-> "lowest"]}

NoRequest == [dest |-> "none", account |-> 0, model |-> "none", effort |-> "none", fresh |-> FALSE]
Requests == {NoRequest} \cup
    [dest : Providers \cup {"gateway"}, account : 1..MaxAccount, model : Models,
     effort : Levels \cup {"omit"}, fresh : BOOLEAN]
NoStart == [provider |-> "none", account |-> 0, catalog |-> "none"]
Starts == {NoStart} \cup [provider : Providers, account : 1..MaxAccount, catalog : {"unread", "ready"}]
Reasons == {"none", "reply", "timeout", "unavailable", "fallback", "cancelled", "changed"}

VARIABLES
    provider,   \* the active connection's provider
    account,    \* each provider's active sign-in
    catalog,    \* each provider's model catalog: "unread" or "ready"
    settings,   \* the fast_talker entry of each provider
    held,       \* the connection `Attempts` was created with ("current", "a")
    main,       \* the main agent's stream: "streaming", "finished", or "cut"
    attempt,    \* each input's attempt: "idle", "running", or "ended"
    cancelled,  \* the host cancelled the input's attempt
    start,      \* the connection active when the input asked
    sent,       \* the request the attempt sent
    settled,    \* what its transport returned: "none", "reply", "timeout", "http"
    reason,     \* the outcome live steering got, or "cancelled" for none
    events      \* events live steering got for the input

vars == <<provider, account, catalog, settings, held, main, attempt, cancelled,
          start, sent, settled, reason, events>>

Init ==
    /\ provider = "codex"
    /\ account = [p \in Providers |-> 1]
    /\ catalog = [p \in Providers |-> "unread"]
    /\ settings \in [Providers -> Entries]
    /\ held = [provider |-> "codex", account |-> 1]
    /\ main = "streaming"
    /\ attempt = [i \in Inputs |-> "idle"]
    /\ cancelled = [i \in Inputs |-> FALSE]
    /\ start = [i \in Inputs |-> NoStart]
    /\ sent = [i \in Inputs |-> NoRequest]
    /\ settled = [i \in Inputs |-> "none"]
    /\ reason = [i \in Inputs |-> "none"]
    /\ events = [i \in Inputs |-> 0]

-----------------------------------------------------------------------------
(* The route: `route.zig` `forConnection` over `fast_talker.resolve`.       *)

\* The entry a steer on provider p reads: only p's own.
EntryOf(p) == settings[IF Bug = "foreign-entry" THEN Other(p) ELSE p]

\* Whether fx knows the levels of model m on provider p with its catalog c.
\* A model the catalog does not list reads as unread.
Known(c, p, m) == c = "ready" /\ m \in Listed

\* The default effort: the lowest listed level by rank, or none at all.
DefaultEffort(c, p, m) ==
    IF Known(c, p, m) /\ LevelsOf(p, m) # {} THEN Lowest(LevelsOf(p, m)) ELSE "omit"

EffortFor(c, p, e) ==
    LET m == e.model IN
    CASE e.effort = "lowest" ->
            IF Bug = "inherits-main-effort" THEN MainEffort ELSE DefaultEffort(c, p, m)
      [] e.effort = "auto" -> "omit"
      [] OTHER ->
            IF ~Known(c, p, m) THEN e.effort
            ELSE IF e.effort \in LevelsOf(p, m) \/ Bug = "unlisted-effort" THEN e.effort
            ELSE DefaultEffort(c, p, m)

\* An entry model the account cannot use: absent from a catalog that lists
\* every model the account can use. The main model always stands.
Unusable(c, p, e) == e.model # "main" /\ c = "ready" /\ Authoritative(p) /\ e.model \notin Listed

\* Where the request goes and whose account it carries.
DestFor(p) ==
    IF Bug = "gateway-route" THEN "gateway"
    ELSE IF Design = "b" THEN p ELSE held.provider
AccountFor(p) == IF Design = "b" THEN account[p] ELSE held.account

-----------------------------------------------------------------------------
(* Input i asks: its route resolves on the active connection. *)
Ask(i) ==
    /\ attempt[i] = "idle"
    /\ LET p == provider
           c == catalog[p]
           e == EntryOf(p)
       IN /\ start' = [start EXCEPT ![i] = [provider |-> p, account |-> account[p], catalog |-> c]]
          /\ IF Unusable(c, p, e) /\ Bug # "unlisted-sends"
             THEN /\ attempt' = [attempt EXCEPT ![i] = "ended"]
                  /\ reason' = [reason EXCEPT ![i] = "fallback"]
                  /\ events' = [events EXCEPT ![i] = 1]
                  /\ UNCHANGED sent
             ELSE /\ attempt' = [attempt EXCEPT ![i] = "running"]
                  /\ sent' = [sent EXCEPT ![i] =
                        [dest |-> DestFor(p), account |-> AccountFor(p), model |-> e.model,
                         effort |-> EffortFor(c, p, e), fresh |-> Bug # "chained"]]
                  /\ UNCHANGED <<reason, events>>
    /\ UNCHANGED <<provider, account, catalog, settings, held, main, cancelled, settled>>

(* The transport of input i's request returns `kind`. *)
Settle(i, kind) ==
    /\ attempt[i] = "running"
    /\ attempt' = [attempt EXCEPT ![i] = "ended"]
    /\ settled' = [settled EXCEPT ![i] = kind]
    /\ IF cancelled[i] /\ Bug # "cancel-reports"
       THEN /\ reason' = [reason EXCEPT ![i] = "cancelled"]
            /\ UNCHANGED events
       ELSE /\ reason' = [reason EXCEPT ![i] =
                  CASE kind = "reply" -> "reply"
                    [] kind = "timeout" -> IF Bug = "timeout-unavailable" THEN "unavailable" ELSE "timeout"
                    [] kind = "http" -> "unavailable"]
            /\ events' = [events EXCEPT ![i] = @ + 1]
    /\ UNCHANGED <<provider, account, catalog, settings, held, main, cancelled, start, sent>>

(* The host cancels input i's request, such as for a withdrawal. *)
Cancel(i) ==
    /\ attempt[i] = "running"
    /\ ~cancelled[i]
    /\ cancelled' = [cancelled EXCEPT ![i] = TRUE]
    /\ main' = IF Bug = "cancel-stops-main" /\ main = "streaming" THEN "cut" ELSE main
    /\ UNCHANGED <<provider, account, catalog, settings, held, attempt, start, sent, settled, reason, events>>

\* Design "a": the host recreates `Attempts` on the new connection. The
\* requests in flight end with the old `Attempts`, and the host fails each
\* input that still waits, since a cancelled attempt tells live steering
\* nothing and the input would wait forever.
Recreate(p, a) ==
    /\ held' = [provider |-> p, account |-> a]
    /\ LET lost == {i \in Inputs : attempt[i] = "running" /\ ~cancelled[i]}
       IN /\ attempt' = [i \in Inputs |-> IF attempt[i] = "running" THEN "ended" ELSE attempt[i]]
          /\ UNCHANGED cancelled
          /\ reason' = [i \in Inputs |->
                CASE i \in lost -> "changed"
                  [] attempt[i] = "running" -> "cancelled"
                  [] OTHER -> reason[i]]
          /\ events' = [i \in Inputs |-> events[i] + (IF i \in lost THEN 1 ELSE 0)]

(* Provider p's sign-in changes: an account switch or a token refresh. *)
SignIn(p) ==
    /\ account[p] < MaxAccount
    /\ account' = [account EXCEPT ![p] = @ + 1]
    /\ IF Design = "a" /\ p = provider
       THEN Recreate(p, account'[p])
       ELSE UNCHANGED <<held, attempt, reason, events>>
    /\ UNCHANGED <<provider, catalog, settings, main, cancelled, start, sent, settled>>

(* The person switches to the other provider. *)
Switch ==
    /\ Switches
    /\ provider' = Other(provider)
    /\ IF Design = "a"
       THEN Recreate(provider', account[provider'])
       ELSE UNCHANGED <<held, attempt, reason, events>>
    /\ UNCHANGED <<account, catalog, settings, main, cancelled, start, sent, settled>>

(* Provider p's model catalog answers. *)
Arrive(p) ==
    /\ catalog[p] = "unread"
    /\ catalog' = [catalog EXCEPT ![p] = "ready"]
    /\ UNCHANGED <<provider, account, settings, held, main, attempt, cancelled, start, sent, settled, reason, events>>

(* The main agent's stream ends on its own. *)
MainEnds ==
    /\ main = "streaming"
    /\ main' = "finished"
    /\ UNCHANGED <<provider, account, catalog, settings, held, attempt, cancelled, start, sent, settled, reason, events>>

Next ==
    \/ \E i \in Inputs : Ask(i) \/ Cancel(i)
    \/ \E i \in Inputs, kind \in {"reply", "timeout", "http"} : Settle(i, kind)
    \/ \E p \in Providers : SignIn(p) \/ Arrive(p)
    \/ Switch
    \/ MainEnds

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK ==
    /\ provider \in Providers
    /\ account \in [Providers -> 1..MaxAccount]
    /\ catalog \in [Providers -> {"unread", "ready"}]
    /\ settings \in [Providers -> Entry]
    /\ held \in [provider : Providers, account : 1..MaxAccount]
    /\ main \in {"streaming", "finished", "cut"}
    /\ attempt \in [Inputs -> {"idle", "running", "ended"}]
    /\ cancelled \in [Inputs -> BOOLEAN]
    /\ start \in [Inputs -> Starts]
    /\ sent \in [Inputs -> Requests]
    /\ settled \in [Inputs -> {"none", "reply", "timeout", "http"}]
    /\ reason \in [Inputs -> Reasons]
    /\ events \in [Inputs -> 0..2]

Sent(i) == sent[i] # NoRequest
Asked(i) == settings[start[i].provider]

(* A request goes to the provider active when it started, never to AI      *)
(* Gateway or another provider.                                            *)
OnConnection == \A i \in Inputs : Sent(i) => sent[i].dest = start[i].provider

(* A request carries the sign-in active when it started.                   *)
AccountAtStart == \A i \in Inputs : Sent(i) => sent[i].account = start[i].account

(* A request names its own provider's entry model, or the main model.      *)
ModelRule == \A i \in Inputs : Sent(i) => sent[i].model = Asked(i).model

(* Unset, the effort is the model's lowest level by rank; with no level    *)
(* known, none at all, and never the main agent's.                         *)
DefaultEffortRule ==
    \A i \in Inputs : Sent(i) /\ Asked(i).effort = "lowest" =>
        sent[i].effort = DefaultEffort(start[i].catalog, start[i].provider, sent[i].model)

(* `auto` sends no effort.                                                 *)
AutoOmits == \A i \in Inputs : Sent(i) /\ Asked(i).effort = "auto" => sent[i].effort = "omit"

(* A named level the model lists is sent as named.                         *)
NamedHonored ==
    \A i \in Inputs : Sent(i) /\ Asked(i).effort \in Levels
        /\ Known(start[i].catalog, start[i].provider, sent[i].model)
        /\ Asked(i).effort \in LevelsOf(start[i].provider, sent[i].model)
        => sent[i].effort = Asked(i).effort

(* Once the model's levels are known, no request names a level the model   *)
(* does not list, so a model without effort support gets none.             *)
EffortListed ==
    \A i \in Inputs : Sent(i) /\ sent[i].effort # "omit"
        /\ Known(start[i].catalog, start[i].provider, sent[i].model)
        => sent[i].effort \in LevelsOf(start[i].provider, sent[i].model)

(* An entry model the account's catalog does not list sends nothing and    *)
(* falls back.                                                             *)
UnlistedSendsNothing ==
    \A i \in Inputs : start[i] # NoStart /\ Unusable(start[i].catalog, start[i].provider, Asked(i)) =>
        ~Sent(i) /\ reason[i] = "fallback"

(* A request starts fresh: no earlier response, no replayed reasoning.     *)
Fresh == \A i \in Inputs : Sent(i) => sent[i].fresh

(* A deadline reports a timeout.                                           *)
TimeoutReported == \A i \in Inputs : settled[i] = "timeout" /\ ~cancelled[i] => reason[i] = "timeout"

(* A cancelled attempt tells live steering nothing, and each input gets    *)
(* at most one event.                                                      *)
CancelledSilent == \A i \in Inputs : cancelled[i] => events[i] = 0
OneEvent == \A i \in Inputs : events[i] <= 1

(* Nothing the Talker does cuts the main agent's stream.                   *)
MainUnaffected == main # "cut"

(* A change of connection never fails a request already in flight: a sign- *)
(* in, such as a token refresh, happens in the background.                 *)
ChangeKeepsAttempts == \A i \in Inputs : reason[i] # "changed"

=============================================================================
