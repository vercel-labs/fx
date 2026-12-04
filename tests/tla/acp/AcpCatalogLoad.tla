------------------------------ MODULE AcpCatalogLoad ------------------------------
(***************************************************************************)
(* The model catalog load of one fx acp process (X153, F39). Each session  *)
(* of the process runs a request that needs the catalog: a config answer   *)
(* or a session answer. The host has one catalog, held for one key (a      *)
(* provider and its access) at a time, and two locks: a session's          *)
(* settings lock and the host's catalog lock.                              *)
(*                                                                         *)
(* A request reads its settings (the key), starts the load for that key    *)
(* under the catalog lock, waits for the load, then installs the result    *)
(* under the catalog lock, and answers. A provider change (SetProvider)     *)
(* changes the session's key and supersedes the catalog's generation, so a  *)
(* load that was started before it is no longer current.                   *)
(*                                                                         *)
(* A request that needs the catalog for a key joins the load for that key  *)
(* that is in flight, if one is, and waits for its end with no lock held.  *)
(* A request for another key does not join it (JoinsOwnKey).               *)
(*                                                                         *)
(* Rules, each a named invariant (RULES.md R2.1, R2.3, R7.2):              *)
(* - NoWaitUnderLock: a request that waits for the network holds neither   *)
(*   its settings lock nor the catalog lock. Holds = "today" is fx before  *)
(*   the fix: the settings and catalog locks are held through the wait.    *)
(* - JoinsOwnKey: a request waits only for a load for its own key.         *)
(* - WitnessJoinerWaits: a joiner waits with no lock held (a witness: it   *)
(*   must be violated, so the joining is reached).                         *)
(* - NoStaleInstall: a load's result is installed only for the key and     *)
(*   generation it was started for. A provider change during a load        *)
(*   discards that load's result.                                          *)
(* - WitnessOverlap: a second request answers while another request's load *)
(*   is in flight. It must be violated, so the model is not vacuous.       *)
(*                                                                         *)
(* Planted bugs (Planted, the knob in the config): wait-under-lock keeps the *)
(* catalog lock through the wait (NoWaitUnderLock); install-stale installs  *)
(* a result without the key and generation check (NoStaleInstall).          *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Sessions,   \* the sessions of the process, each with its own request
    Keys,       \* the catalog keys: a provider and its access
    MaxProv,    \* provider changes the model makes, in all
    MaxRetry,   \* times a request reads its settings again after a provider change
    Holds,      \* "fixed": a load waits with no lock held; "today": both locks held
    Planted     \* "none", "wait-under-lock", or "install-stale"

None == "none"

VARIABLES
    sphase,     \* [Sessions -> {"idle", "read", "loading", "installed", "answered"}]
    skey,       \* [Sessions -> Keys]: the key the session's settings name
    sgen,       \* [Sessions -> Nat]: the session's settings generation, bumped on a provider change
    rgen,       \* [Sessions -> Nat]: sgen when the request read its settings
    shold,      \* [Sessions -> BOOLEAN]: the session's settings lock is held
    cHold,      \* Sessions \cup {None}: the holder of the catalog lock
    wanted,     \* Keys \cup {None}: the key the catalog serves, or None once superseded
    gen,        \* Nat: the catalog generation
    load,       \* [Sessions -> [key, gen, state]]: the session's load
    installed,  \* Keys \cup {None}: the key of the installed catalog
    stale,      \* ghost: an install took a result for a key or generation it did not start for
    own,        \* [Sessions -> Sessions]: the session whose load a request waits on (itself, or a joined one)
    provs,      \* Nat: provider changes so far
    retries     \* [Sessions -> Nat]

vars == <<sphase, skey, sgen, rgen, shold, cHold, wanted, gen, load, installed, stale, provs, retries, own>>

\* A load's result is current when it was started for the key and generation the catalog now wants.
Current(s) == load[own[s]].gen = gen /\ load[own[s]].key = wanted /\ wanted # None

\* The sessions whose load a request could join: running, for its key, in the current generation.
Joinable(s) == {t \in Sessions :
    t # s /\ sphase[t] = "loading" /\ own[t] = t /\ load[t].state = "running"
    /\ load[t].key = skey[s] /\ load[t].gen = gen /\ wanted = skey[s]}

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
    /\ provs = 0
    /\ retries = [s \in Sessions |-> 0]
    /\ own = [s \in Sessions |-> s]

\* A request takes its settings lock and records the settings generation.
Read(s) ==
    /\ sphase[s] = "idle" /\ ~shold[s]
    /\ sphase' = [sphase EXCEPT ![s] = "read"]
    /\ shold' = [shold EXCEPT ![s] = TRUE]
    /\ rgen' = [rgen EXCEPT ![s] = sgen[s]]
    /\ UNCHANGED <<skey, sgen, cHold, wanted, gen, load, installed, stale, provs, retries, own>>

\* Under the catalog lock, the request starts the load for its key. A key other
\* than the one the catalog wants supersedes the generation.
Begin(s) ==
    /\ sphase[s] = "read" /\ shold[s]
    /\ cHold = None
    /\ LET k == skey[s]
           newgen == IF wanted = k THEN gen ELSE gen + 1
       IN IF Joinable(s) # {}
          THEN \* join the load in flight for this key
               /\ own' = [own EXCEPT ![s] = CHOOSE t \in Joinable(s) : TRUE]
               /\ UNCHANGED <<wanted, gen, load>>
          ELSE \* start the load for this key
               /\ wanted' = k
               /\ gen' = newgen
               /\ load' = [load EXCEPT ![s] = [key |-> k, gen |-> newgen, state |-> "running"]]
               /\ own' = [own EXCEPT ![s] = s]
    /\ sphase' = [sphase EXCEPT ![s] = "loading"]
    /\ cHold' = IF KeepsCatalog THEN s ELSE None
    /\ shold' = [shold EXCEPT ![s] = (Holds = "today")]
    /\ UNCHANGED <<skey, sgen, rgen, installed, stale, provs, retries>>

\* The network answers. This is the wait's end; the request does not run it.
Finish(s) ==
    /\ sphase[s] = "loading" /\ own[s] = s /\ load[s].state = "running"
    /\ load' = [load EXCEPT ![s].state = "finished"]
    /\ UNCHANGED <<sphase, skey, sgen, rgen, shold, cHold, wanted, gen, installed, stale, provs, retries, own>>

\* The result is current: install it under the catalog lock.
Adopt(s) ==
    /\ sphase[s] = "loading" /\ load[own[s]].state = "finished"
    /\ cHold \in {None, s}
    /\ (Planted = "install-stale" \/ Current(s))
    /\ installed' = load[own[s]].key
    /\ stale' = (stale \/ ~Current(s))
    /\ sphase' = [sphase EXCEPT ![s] = "installed"]
    /\ cHold' = IF KeepsCatalog THEN s ELSE None
    /\ UNCHANGED <<skey, sgen, rgen, shold, wanted, gen, load, provs, retries, own>>

\* The result is not current (a provider change superseded it): drop it.
Discard(s) ==
    /\ sphase[s] = "loading" /\ load[own[s]].state = "finished"
    /\ cHold \in {None, s}
    /\ Planted /= "install-stale"
    /\ ~Current(s)
    /\ sphase' = [sphase EXCEPT ![s] = "installed"]
    /\ cHold' = IF KeepsCatalog THEN s ELSE None
    /\ UNCHANGED <<skey, sgen, rgen, shold, wanted, gen, load, installed, stale, provs, retries, own>>

\* The request answers from the catalog. A provider change during the request
\* sends it back to read its settings again, once; after that it answers as it can.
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
    /\ UNCHANGED <<skey, sgen, rgen, wanted, gen, installed, stale, provs, load>>

\* A provider change of a session: its settings lock and the catalog lock are
\* free, its settings generation moves on, and the catalog is superseded.
SetProvider(s) ==
    /\ provs < MaxProv
    /\ ~shold[s] /\ cHold = None
    /\ \E k \in Keys \ {skey[s]} :
        /\ skey' = [skey EXCEPT ![s] = k]
    /\ sgen' = [sgen EXCEPT ![s] = sgen[s] + 1]
    /\ gen' = gen + 1
    /\ wanted' = None
    /\ provs' = provs + 1
    /\ UNCHANGED <<sphase, rgen, shold, cHold, load, installed, stale, retries, own>>

Next ==
    \E s \in Sessions :
        Read(s) \/ Begin(s) \/ Finish(s) \/ Adopt(s) \/ Discard(s) \/ Answer(s) \/ SetProvider(s)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Forbids a variable outside its type.
TypeOK ==
    /\ sphase \in [Sessions -> {"idle", "read", "loading", "installed", "answered"}]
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
    /\ provs \in 0..MaxProv
    /\ retries \in [Sessions -> 0..MaxRetry]
    /\ own \in [Sessions -> Sessions]

\* A request that waits for the network holds no lock.
NoWaitUnderLock ==
    \A s \in Sessions : sphase[s] = "loading" => (~shold[s] /\ cHold # s)

\* An install takes a result only for the key and generation it was started for.
NoStaleInstall == ~stale

\* A request waits only for a load for its own key (a settings change since it
\* joined makes its install fail by generation, so that case is allowed).
JoinsOwnKey ==
    \A s \in Sessions :
        (sphase[s] = "loading" /\ own[s] # s) => (load[own[s]].key = skey[s] \/ sgen[s] # rgen[s])

\* Witness: a joiner waits for its owner's load with no lock held.
WitnessJoinerWaits ==
    ~(\E s \in Sessions : own[s] # s /\ sphase[s] = "loading" /\ ~shold[s] /\ cHold # s)

\* Witness: a second request answers while another one's load is still running.
WitnessOverlap ==
    ~(\E s, t \in Sessions :
        s # t /\ sphase[s] = "loading" /\ load[s].state = "running" /\ sphase[t] = "answered")

=============================================================================
