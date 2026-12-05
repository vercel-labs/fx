------------------------------ MODULE AcpCatalogLoad ------------------------------
(***************************************************************************)
(* The model catalog load of one fx acp process (X153, F39). Each session  *)
(* of the process makes requests that need the catalog: a session answer,  *)
(* a config change, or a provider switch. The host has one catalog, held   *)
(* for one key (a provider and its access) at a time, and two locks: a     *)
(* session's settings lock and the host's catalog lock.                    *)
(*                                                                         *)
(* A request reads its settings (the key), then under the catalog lock     *)
(* either answers at once, joins a load in flight, or starts one. It waits *)
(* for a load it joined or started with no lock held, then installs the    *)
(* result under the catalog lock, and answers. A provider switch fetches   *)
(* its catalog with no lock held, then commits under the locks: it adopts  *)
(* the list it fetched, and a load in flight for the old generation no     *)
(* longer installs.                                                        *)
(*                                                                         *)
(* Rules, each a named invariant or a witness (RULES.md R2.1, R2.3, R7.2): *)
(* - NoWaitUnderLock: a request that waits, or a switch that fetches,      *)
(*   holds neither its settings lock nor the catalog lock. Planted:        *)
(*   wait-under-lock keeps the catalog lock through a wait; switch-under-   *)
(*   lock keeps the settings lock through a switch's fetch.                *)
(* - NoStaleInstall: a result installs only for the key and generation it   *)
(*   was started for, and the installer's own key. Planted: install-stale   *)
(*   installs without that check.                                          *)
(* - JoinsOwnKey: a request waits only for a load for its own key, or for a *)
(*   load started before a settings change, which installs nothing stale.  *)
(* - NoJoinWhenLoaded: a refresh in flight for a list already loaded        *)
(*   answers at once; a request never waits for it. Planted: refresh-waits  *)
(*   waits for it anyway.                                                  *)
(* - NoEarlyCold: a cold load (no list for the key yet) is joined by every  *)
(*   request that needs it, so no request answers from another list while  *)
(*   the cold load runs. Planted: cold-answers-at-once answers at once.     *)
(* - WitnessJoinerWaits: a joiner waits with no lock held (must be violated, *)
(*   so the joining is reached).                                           *)
(* - WitnessOverlap: a second request answers while another's load is in   *)
(*   flight (must be violated, so the model is not vacuous).               *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Sessions,   \* the sessions of the process, each with its own requests
    Keys,       \* the catalog keys: a provider and its access
    MaxProv,    \* provider switches the model makes, in all
    MaxRetry,   \* times a request reads its settings again after a switch
    Holds,      \* "fixed": a load waits with no lock held; "today": both locks held
    Planted     \* "none", "wait-under-lock", "install-stale", "switch-under-lock",
                \* "refresh-waits", or "cold-answers-at-once"

None == "none"

VARIABLES
    sphase,     \* [Sessions -> {"idle", "read", "switching", "loading", "installed", "answered"}]
    skey,       \* [Sessions -> Keys]: the key the session's settings name
    sgen,       \* [Sessions -> Nat]: the session's settings generation, bumped on a switch
    rgen,       \* [Sessions -> Nat]: sgen when the request read its settings
    shold,      \* [Sessions -> BOOLEAN]: the session's settings lock is held
    cHold,      \* Sessions \cup {None}: the holder of the catalog lock
    wanted,     \* Keys \cup {None}: the key the catalog's generation serves
    gen,        \* Nat: the catalog generation
    load,       \* [Sessions -> [key, gen, state]]: the load a session started
    installed,  \* Keys \cup {None}: the key of the list the catalog holds
    stale,      \* ghost: an install took a result it was not current for
    joinedLoaded, \* ghost: a request joined a load while the list was already loaded
    earlyCold,    \* ghost: a request answered at once while a cold load for its key ran
    provs,      \* Nat: provider switches so far
    retries,    \* [Sessions -> Nat]
    own         \* [Sessions -> Sessions]: the session whose load a request waits on

vars == <<sphase, skey, sgen, rgen, shold, cHold, wanted, gen, load, installed,
          stale, joinedLoaded, earlyCold, provs, retries, own>>

\* A load's result is current when it was started for the key and generation the catalog now wants.
Current(s) == load[own[s]].gen = gen /\ load[own[s]].key = wanted /\ wanted # None

\* The loads a request could join: running, for its key, in the current generation.
Joinable(s) == {t \in Sessions :
    t # s /\ sphase[t] = "loading" /\ own[t] = t /\ load[t].state = "running"
    /\ load[t].key = skey[s] /\ load[t].gen = gen /\ wanted = skey[s]}

\* A refresh in flight for a list already loaded for the request's key.
Refreshing(s) == installed = skey[s] /\ Joinable(s) # {}

\* A cold load in flight for the request's key, with no list for that key yet.
ColdLoading(s) == installed # skey[s] /\ Joinable(s) # {}

\* The catalog lock is held through a request's wait, under today's code and the wait-under-lock bug.
KeepsCatalog == Holds = "today" \/ Planted = "wait-under-lock"

Init ==
    /\ sphase = [s \in Sessions |-> "idle"]
    /\ skey \in [Sessions -> Keys]
    /\ sgen = [s \in Sessions |-> 0]
    /\ rgen = [s \in Sessions |-> 0]
    /\ shold = [s \in Sessions |-> FALSE]
    /\ cHold = None
    /\ wanted = None
    /\ gen = 0
    /\ load = [s \in Sessions |-> [key |-> None, gen |-> 0, state |-> "none"]]
    /\ installed = None
    /\ stale = FALSE
    /\ joinedLoaded = FALSE
    /\ earlyCold = FALSE
    /\ provs = 0
    /\ retries = [s \in Sessions |-> 0]
    /\ own = [s \in Sessions |-> s]

\* A request takes its settings lock and records the settings generation.
Read(s) ==
    /\ sphase[s] = "idle" /\ ~shold[s]
    /\ sphase' = [sphase EXCEPT ![s] = "read"]
    /\ shold' = [shold EXCEPT ![s] = TRUE]
    /\ rgen' = [rgen EXCEPT ![s] = sgen[s]]
    /\ UNCHANGED <<skey, sgen, cHold, wanted, gen, load, installed, stale,
                   joinedLoaded, earlyCold, provs, retries, own>>

\* Under the catalog lock, the request answers at once from a refresh in flight
\* (fixed), or joins a load in flight, or starts the load for its key.
Begin(s) ==
    /\ sphase[s] = "read" /\ shold[s]
    /\ cHold = None
    /\ IF (Planted /= "refresh-waits" /\ Refreshing(s))
          \/ (Planted = "cold-answers-at-once" /\ ColdLoading(s))
       THEN /\ sphase' = [sphase EXCEPT ![s] = "answered"]
            /\ shold' = [shold EXCEPT ![s] = FALSE]
            /\ earlyCold' = (earlyCold \/ ColdLoading(s))
            /\ UNCHANGED <<wanted, gen, load, own, joinedLoaded, cHold>>
       ELSE /\ sphase' = [sphase EXCEPT ![s] = "loading"]
            /\ cHold' = IF KeepsCatalog THEN s ELSE None
            /\ shold' = [shold EXCEPT ![s] = (Holds = "today")]
            /\ IF Joinable(s) # {}
               THEN /\ own' = [own EXCEPT ![s] = CHOOSE t \in Joinable(s) : TRUE]
                    /\ joinedLoaded' = (joinedLoaded \/ installed = skey[s])
                    /\ UNCHANGED <<wanted, gen, load, earlyCold>>
               ELSE LET newgen == IF wanted = skey[s] THEN gen ELSE gen + 1
                    IN /\ wanted' = skey[s]
                       /\ gen' = newgen
                       /\ load' = [load EXCEPT ![s] = [key |-> skey[s], gen |-> newgen, state |-> "running"]]
                       /\ own' = [own EXCEPT ![s] = s]
                       /\ UNCHANGED <<joinedLoaded, earlyCold>>
    /\ UNCHANGED <<skey, sgen, rgen, installed, stale, provs, retries>>

\* The network answers. This is the wait's end; the request does not run it.
Finish(s) ==
    /\ sphase[s] = "loading" /\ own[s] = s /\ load[s].state = "running"
    /\ load' = [load EXCEPT ![s].state = "finished"]
    /\ UNCHANGED <<sphase, skey, sgen, rgen, shold, cHold, wanted, gen, installed,
                   stale, joinedLoaded, earlyCold, provs, retries, own>>

\* The result is current: install it under the catalog lock. The result is
\* stale when it was not current, or it is for a key other than the installer's.
Adopt(s) ==
    /\ sphase[s] = "loading" /\ load[own[s]].state = "finished"
    /\ cHold \in {None, s}
    /\ (Planted = "install-stale" \/ Current(s))
    /\ installed' = load[own[s]].key
    /\ stale' = (stale \/ ~Current(s) \/ load[own[s]].key # skey[s])
    /\ sphase' = [sphase EXCEPT ![s] = "installed"]
    /\ cHold' = IF KeepsCatalog THEN s ELSE None
    /\ UNCHANGED <<skey, sgen, rgen, shold, wanted, gen, load, joinedLoaded,
                   earlyCold, provs, retries, own>>

\* The result is not current (a switch superseded it): drop it.
Discard(s) ==
    /\ sphase[s] = "loading" /\ load[own[s]].state = "finished"
    /\ cHold \in {None, s}
    /\ Planted /= "install-stale"
    /\ ~Current(s)
    /\ sphase' = [sphase EXCEPT ![s] = "installed"]
    /\ cHold' = IF KeepsCatalog THEN s ELSE None
    /\ UNCHANGED <<skey, sgen, rgen, shold, wanted, gen, load, installed, stale,
                   joinedLoaded, earlyCold, provs, retries, own>>

\* The request answers from the catalog. A switch during the request sends it
\* back to read its settings again, once; after that it answers as it can.
Answer(s) ==
    /\ sphase[s] = "installed"
    /\ cHold \in {None, s}
    /\ \A t \in Sessions : t = s \/ own[t] # s \/ sphase[t] # "loading"
    /\ IF sgen[s] = rgen[s] \/ retries[s] >= MaxRetry
       THEN /\ sphase' = [sphase EXCEPT ![s] = "answered"]
            /\ retries' = retries
       ELSE /\ sphase' = [sphase EXCEPT ![s] = "idle"]
            /\ retries' = [retries EXCEPT ![s] = retries[s] + 1]
    /\ cHold' = IF cHold = s THEN None ELSE cHold
    /\ shold' = [shold EXCEPT ![s] = FALSE]
    /\ own' = [own EXCEPT ![s] = s]
    /\ UNCHANGED <<skey, sgen, rgen, wanted, gen, installed, stale, joinedLoaded,
                   earlyCold, provs, load>>

\* A provider switch fetches its target's catalog. Its settings lock is free:
\* the fetch runs before the settings lock is taken (site 7).
SwitchBegin(s) ==
    /\ provs < MaxProv
    /\ \A t \in Sessions : sphase[t] # "switching"
    /\ sphase[s] = "idle" /\ ~shold[s]
    /\ sphase' = [sphase EXCEPT ![s] = "switching"]
    /\ shold' = [shold EXCEPT ![s] = (Planted = "switch-under-lock")]
    /\ UNCHANGED <<skey, sgen, rgen, cHold, wanted, gen, load, installed, stale,
                   joinedLoaded, earlyCold, provs, retries, own>>

\* The switch commits under the catalog lock: its key and settings generation
\* change, the catalog adopts the list it fetched, and every load in flight for
\* the old generation is no longer current.
SwitchCommit(s) ==
    /\ sphase[s] = "switching"
    /\ cHold = None
    /\ \E k \in Keys \ {skey[s]} :
        /\ skey' = [skey EXCEPT ![s] = k]
        /\ sgen' = [sgen EXCEPT ![s] = sgen[s] + 1]
        /\ gen' = gen + 1
        /\ wanted' = k
        /\ installed' = k
    /\ provs' = provs + 1
    /\ sphase' = [sphase EXCEPT ![s] = "idle"]
    /\ shold' = [shold EXCEPT ![s] = FALSE]
    /\ UNCHANGED <<rgen, cHold, load, stale, joinedLoaded, earlyCold, retries, own>>

Next ==
    \E s \in Sessions :
        Read(s) \/ Begin(s) \/ Finish(s) \/ Adopt(s) \/ Discard(s) \/ Answer(s)
        \/ SwitchBegin(s) \/ SwitchCommit(s)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Forbids a variable outside its type.
TypeOK ==
    /\ sphase \in [Sessions -> {"idle", "read", "switching", "loading", "installed", "answered"}]
    /\ skey \in [Sessions -> Keys]
    /\ sgen \in [Sessions -> 0..MaxProv]
    /\ rgen \in [Sessions -> 0..MaxProv]
    /\ shold \in [Sessions -> BOOLEAN]
    /\ cHold \in Sessions \cup {None}
    /\ wanted \in Keys \cup {None}
    /\ gen \in 0..(MaxProv + 4)
    /\ load \in [Sessions -> [key : Keys \cup {None}, gen : 0..(MaxProv + 4), state : {"none", "running", "finished"}]]
    /\ installed \in Keys \cup {None}
    /\ stale \in BOOLEAN
    /\ joinedLoaded \in BOOLEAN
    /\ earlyCold \in BOOLEAN
    /\ provs \in 0..MaxProv
    /\ retries \in [Sessions -> 0..MaxRetry]
    /\ own \in [Sessions -> Sessions]

\* A request that waits for the network, or a switch that fetches, holds no lock.
NoWaitUnderLock ==
    \A s \in Sessions : sphase[s] \in {"loading", "switching"} => (~shold[s] /\ cHold # s)

\* An install takes a result only for the key and generation it was started for.
NoStaleInstall == ~stale

\* A request waits only for a load for its own key (a settings change since it
\* joined makes its install fail by generation, so that case is allowed).
JoinsOwnKey ==
    \A s \in Sessions :
        (sphase[s] = "loading" /\ own[s] # s) => (load[own[s]].key = skey[s] \/ sgen[s] # rgen[s])

\* A refresh in flight for a loaded list is answered at once; no request joins it.
NoJoinWhenLoaded == ~joinedLoaded

\* A cold load is joined by every request that needs it: none answers early from another list.
NoEarlyCold == ~earlyCold

\* Witness: a joiner waits for its owner's load with no lock held.
WitnessJoinerWaits ==
    ~(\E s \in Sessions : own[s] # s /\ sphase[s] = "loading" /\ ~shold[s] /\ cHold # s)

\* Witness: a second request answers while another one's load is still running.
WitnessOverlap ==
    ~(\E s, t \in Sessions :
        s # t /\ sphase[s] = "loading" /\ load[s].state = "running" /\ sphase[t] = "answered")

=============================================================================
