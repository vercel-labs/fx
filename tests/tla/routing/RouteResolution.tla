------------------------- MODULE RouteResolution -------------------------
(***************************************************************************)
(* Concurrent catalog load, turn resolution, login expiry or pause,        *)
(* explicit `--provider` override, and side-call login pinning for         *)
(* simultaneous connected logins (`src/core/routing/routing.zig`).         *)
(*                                                                         *)
(* Note: the pure routing decision (`src/core/routing/`) is landed, while  *)
(* host-side catalog loading, stop-card continuation, and side-call        *)
(* pinning (`RouteTarget`) land in follow-up changes.                      *)
(*                                                                         *)
(* Priority order is fixed as `<<"codex", "team-a", "team-b">>`.           *)
(* - `"gpt"` is served by `"codex"` (bare) and `"team-a"` (prefixed), and  *)
(*   matches `"codex"`'s maker+family prefix.                              *)
(* - `"shared"` is served by `"team-a"` and `"team-b"`.                    *)
(* - `"exclusive"` is served only by `"team-b"`.                           *)
(*                                                                         *)
(* Invariants:                                                             *)
(* - `NoSilentPaidFallback`: an automatic resolution without `--provider`  *)
(*   never routes to a paid team when a higher-priority login matches the  *)
(*   prefix or serves the model (explicit user continuation after a block  *)
(*   is allowed because it sets `chosen_by_user`).                         *)
(* - `ExplicitProviderWins`: whenever `--provider` names a login, the      *)
(*   running turn routes strictly to that login.                           *)
(* - `ExclusiveTeamOnlyWhenAbsent`: an automatic resolution without        *)
(*   `--provider` picks `"team-b"` only when `"team-a"` does not serve     *)
(*   the model.                                                            *)
(* - `SideCallMatchesChatLogin`: every active side call stays pinned to    *)
(*   the chat turn's own `route`, even if `default_login` changes.         *)
(*                                                                         *)
(* Mutants:                                                                *)
(* - `"silent_paid_fallback"`: skips a loading, failed, or unhealthy       *)
(*   direct subscription onto the next ready login.                        *)
(* - `"sidecall_crosses_login"`: starts a side call on `default_login`     *)
(*   instead of the chat's bound `route`.                                  *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANT Mutant

ASSUME Mutant \in {"none", "silent_paid_fallback", "sidecall_crosses_login"}

Logins == {"codex", "team-a", "team-b"}
Order == <<"codex", "team-a", "team-b">>
Models == {"gpt", "shared", "exclusive"}
ExplicitChoices == {"none", "codex", "team-a", "team-b"}
CatalogStates == {"loading", "disk_copy", "live", "failed"}
HealthStates == {"ready", "paused", "needs_sign_in"}
ChatStates == {"idle", "waiting", "running", "blocked"}

IsDirectSub(l) == l = "codex"
IsPaid(l) == l \in {"team-a", "team-b"}
MatchesPrefix(l, m) == l = "codex" /\ m = "gpt"
IsAvailable(s) == s \in {"disk_copy", "live"}
Eligible(exp, l) == exp = "none" \/ exp = l

Serves(l, m) ==
    CASE l = "codex"  -> m = "gpt"
      [] l = "team-a" -> m \in {"gpt", "shared"}
      [] l = "team-b" -> m \in {"shared", "exclusive"}

VARIABLES
    cat,            \* per-login catalog state
    health,         \* per-login auth or pause health
    chat,           \* current chat lifecycle state
    req_model,      \* requested model while waiting, blocked, or running
    explicit,       \* `--provider` override for the pending or running turn
    route,          \* bound login while running, else "none"
    chosen_by_user, \* TRUE only after explicit continuation from a block
    route_model,    \* model bound to the running turn
    route_explicit, \* `--provider` override bound to the running turn
    side_call,      \* login of an active side call, else "none"
    default_login   \* global default or active login outside this chat

turn_vars == <<chat, req_model, explicit, route, chosen_by_user, route_model, route_explicit>>
vars == <<cat, health, chat, req_model, explicit, route, chosen_by_user, route_model, route_explicit, side_call, default_login>>

TypeOK ==
    /\ cat \in [Logins -> CatalogStates]
    /\ health \in [Logins -> HealthStates]
    /\ chat \in ChatStates
    /\ req_model \in Models
    /\ explicit \in ExplicitChoices
    /\ route \in Logins \cup {"none"}
    /\ chosen_by_user \in BOOLEAN
    /\ route_model \in Models
    /\ route_explicit \in ExplicitChoices
    /\ side_call \in Logins \cup {"none"}
    /\ default_login \in Logins

Init ==
    /\ \E s \in {"loading", "disk_copy"} :
        cat = [l \in Logins |-> IF l = "codex" THEN s ELSE "live"]
    /\ health = [l \in Logins |-> "ready"]
    /\ chat = "idle"
    /\ req_model = "gpt"
    /\ explicit = "none"
    /\ route = "none"
    /\ chosen_by_user = FALSE
    /\ route_model = "gpt"
    /\ route_explicit = "none"
    /\ side_call = "none"
    /\ default_login = "team-a"

CanServe(l, m) == IsAvailable(cat[l]) /\ Serves(l, m)

StopIndices(m, exp) ==
    { i \in 1..Len(Order) :
        LET l == Order[i] IN
        /\ Eligible(exp, l)
        /\ \/ CanServe(l, m)
           \/ (IsDirectSub(l) /\ MatchesPrefix(l, m) /\ cat[l] \in {"loading", "failed"}) }

MutantStopIndices(m, exp) ==
    { i \in 1..Len(Order) :
        LET l == Order[i] IN
        /\ Eligible(exp, l)
        /\ IF IsDirectSub(l)
           THEN CanServe(l, m) /\ health[l] = "ready"
           ELSE CanServe(l, m) }

ActiveStopIndices(m, exp) ==
    IF Mutant = "silent_paid_fallback"
    THEN MutantStopIndices(m, exp)
    ELSE StopIndices(m, exp)

FirstStop(S) == CHOOSE i \in S : \A j \in S : i <= j

Resolve(m, exp) ==
    LET S == ActiveStopIndices(m, exp) IN
    IF S = {} THEN
        /\ chat' = "idle"
        /\ req_model' = "gpt"
        /\ explicit' = "none"
        /\ route' = "none"
        /\ chosen_by_user' = FALSE
        /\ route_model' = "gpt"
        /\ route_explicit' = "none"
    ELSE
        LET l == Order[FirstStop(S)] IN
        IF IsAvailable(cat[l]) /\ health[l] = "ready" THEN
            /\ chat' = "running"
            /\ req_model' = m
            /\ explicit' = exp
            /\ route' = l
            /\ chosen_by_user' = FALSE
            /\ route_model' = m
            /\ route_explicit' = exp
        ELSE IF ~IsAvailable(cat[l]) /\ cat[l] = "loading" THEN
            /\ chat' = "waiting"
            /\ req_model' = m
            /\ explicit' = exp
            /\ route' = "none"
            /\ chosen_by_user' = FALSE
            /\ route_model' = "gpt"
            /\ route_explicit' = "none"
        ELSE
            /\ chat' = "blocked"
            /\ req_model' = m
            /\ explicit' = exp
            /\ route' = "none"
            /\ chosen_by_user' = FALSE
            /\ route_model' = "gpt"
            /\ route_explicit' = "none"

CatalogTransition ==
    \E s \in CatalogStates :
        /\ s # cat["codex"]
        /\ (cat["codex"] = "loading" => s \in {"disk_copy", "live", "failed"})
        /\ (cat["codex"] = "disk_copy" => s \in {"live", "failed"})
        /\ (cat["codex"] = "failed" => s = "loading")
        /\ (cat["codex"] = "live" => s = "loading")
        /\ cat' = [cat EXCEPT !["codex"] = s]
        /\ UNCHANGED <<health, side_call, default_login>>
        /\ UNCHANGED turn_vars

HealthChange ==
    \E l \in Logins, h \in HealthStates :
        /\ h # health[l]
        /\ health' = [health EXCEPT ![l] = h]
        /\ UNCHANGED <<cat, side_call, default_login>>
        /\ UNCHANGED turn_vars

SwitchDefault ==
    \E l \in Logins :
        /\ l # default_login
        /\ default_login' = l
        /\ UNCHANGED <<cat, health, side_call>>
        /\ UNCHANGED turn_vars

StartTurn ==
    /\ chat = "idle"
    /\ \E m \in Models, exp \in ExplicitChoices : Resolve(m, exp)
    /\ UNCHANGED <<cat, health, side_call, default_login>>

RetryWaiting ==
    /\ chat = "waiting"
    /\ Resolve(req_model, explicit)
    /\ UNCHANGED <<cat, health, side_call, default_login>>

ContinueOnAlt ==
    /\ chat = "blocked"
    /\ \E alt \in Logins :
        /\ Eligible(explicit, alt)
        /\ CanServe(alt, req_model)
        /\ health[alt] = "ready"
        /\ chat' = "running"
        /\ route' = alt
        /\ chosen_by_user' = TRUE
        /\ route_model' = req_model
        /\ route_explicit' = explicit
    /\ UNCHANGED <<cat, health, req_model, explicit, side_call, default_login>>

CancelPending ==
    /\ chat \in {"waiting", "blocked"}
    /\ chat' = "idle"
    /\ req_model' = "gpt"
    /\ explicit' = "none"
    /\ route' = "none"
    /\ chosen_by_user' = FALSE
    /\ route_model' = "gpt"
    /\ route_explicit' = "none"
    /\ UNCHANGED <<cat, health, side_call, default_login>>

StartSideCall ==
    /\ chat = "running"
    /\ side_call = "none"
    /\ side_call' = IF Mutant = "sidecall_crosses_login" THEN default_login ELSE route
    /\ UNCHANGED <<cat, health, default_login>>
    /\ UNCHANGED turn_vars

FinishSideCall ==
    /\ side_call # "none"
    /\ side_call' = "none"
    /\ UNCHANGED <<cat, health, default_login>>
    /\ UNCHANGED turn_vars

FailRunningTurn ==
    /\ chat = "running"
    /\ side_call = "none"
    /\ health[route] # "ready"
    /\ chat' = "blocked"
    /\ req_model' = route_model
    /\ explicit' = route_explicit
    /\ route' = "none"
    /\ chosen_by_user' = FALSE
    /\ route_model' = "gpt"
    /\ route_explicit' = "none"
    /\ UNCHANGED <<cat, health, side_call, default_login>>

FinishTurn ==
    /\ chat = "running"
    /\ side_call = "none"
    /\ chat' = "idle"
    /\ req_model' = "gpt"
    /\ explicit' = "none"
    /\ route' = "none"
    /\ chosen_by_user' = FALSE
    /\ route_model' = "gpt"
    /\ route_explicit' = "none"
    /\ UNCHANGED <<cat, health, side_call, default_login>>

Next ==
    \/ CatalogTransition
    \/ HealthChange
    \/ SwitchDefault
    \/ StartTurn
    \/ RetryWaiting
    \/ ContinueOnAlt
    \/ CancelPending
    \/ StartSideCall
    \/ FinishSideCall
    \/ FailRunningTurn
    \/ FinishTurn

Spec == Init /\ [][Next]_vars

NoSilentPaidFallback ==
    (chat = "running" /\ ~chosen_by_user /\ route_explicit = "none" /\ IsPaid(route)) =>
        /\ ~MatchesPrefix("codex", route_model)
        /\ \A i \in 1..Len(Order) :
            Order[i] = route =>
                \A j \in 1..(i - 1) : ~Serves(Order[j], route_model)

ExplicitProviderWins ==
    (chat = "running" /\ route_explicit # "none") => route = route_explicit

ExclusiveTeamOnlyWhenAbsent ==
    (chat = "running" /\ ~chosen_by_user /\ route_explicit = "none" /\ route = "team-b") =>
        ~Serves("team-a", route_model)

SideCallMatchesChatLogin ==
    side_call # "none" => (chat = "running" /\ side_call = route)

=============================================================================
