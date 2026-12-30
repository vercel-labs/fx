------------------------- MODULE ConnectedAccounts -------------------------
(***************************************************************************)
(* Reading every connected account at once (src/usage/accounts.zig).       *)
(*                                                                         *)
(* Several fx processes share one usage cache, one file per sign-in        *)
(* (src/usage/cache.zig). Each process reads the accounts of its built-in  *)
(* providers, such as AI Gateway and Grok, and lists its configured        *)
(* connections without fetching them. An account is signed in as one of   *)
(* the provider's accounts, 1..N, or not connected (0). Each account has   *)
(* its own fetch, 60-second floor, 15-minute timer, failure, and in-memory *)
(* copy of its cache entry, as one usage.Dashboard does for one sign-in.   *)
(*                                                                         *)
(* The host opens the reader with the sign-ins it found (Open), which may  *)
(* switch or drop an account's sign-in while a fetch runs. Ctrl+R refreshes *)
(* every idle account (Manual). Poll is the reader's tick: an account's    *)
(* owed first fetch and its timer. A fetch completes, fails, or ends       *)
(* cancelled after its sign-in was dropped.                                *)
(*                                                                         *)
(* Variant selects the design or a planted defect; check.sh lists them.    *)
(*   "design"   one independent fetch per account (src/usage/accounts.zig) *)
(*   "current"  today's /usage: only the active provider's account         *)
(*   "serial"   design B, one fetch at a time across a process's accounts  *)
(*   others     one guard of the design removed, named in check.sh         *)
(* Time is abstract: one tick is longer than FLOOR's 60 seconds.           *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,       \* fx processes sharing one home folder
    BuiltIn,     \* built-in providers with an account
    Configured,  \* configured connections: listed, never fetched
    Switchable,  \* built-ins whose sign-in may move to another account
    N,           \* accounts per provider
    None,
    FLOOR, TIMER, MAXT,
    Active,      \* the active provider, the one today's /usage reads
    Hostile,     \* fetches may fail, and sign-ins may drop or switch
    Variant

ASSUME FLOOR \in Nat \ {0} /\ TIMER \in Nat /\ TIMER > FLOOR /\ N \in Nat \ {0}
ASSUME Active \in BuiltIn /\ Switchable \subseteq BuiltIn /\ Hostile \in BOOLEAN
ASSUME Variant \in {"design", "current", "serial", "manual-overlap",
                    "probe-configured", "startup-fetch", "timer-skips-floor",
                    "store-under-current", "keep-entry-on-switch", "install-any"}

Accts == BuiltIn \cup Configured
Times == 0..MAXT
Opt(S) == S \cup {None}
Who(a) == IF a \in Switchable THEN 0..N ELSE 0..1
Stamp == [owner : 1..N, at : Times]
Fetch == [n : 0..N, at : Times, cancelled : BOOLEAN, early : BOOLEAN]
Hidden == [n |-> 0, stamp |-> None, status |-> "hidden"]

VARIABLES
    now,
    open,       \* the reader is on screen, per process
    ever,       \* ghost: the reader has been opened, per process
    signed,     \* per process and built-in: the account signed in, or 0
    fetch,      \* per process and account: the fetches in flight
    lastStart,  \* when the account's last fetch started, or None
    failedAt,   \* when the account's last fetch failed, or None
    failed,     \* the account's last fetch failed
    owed,       \* a new sign-in waits for its first fetch
    entry,      \* the account's in-memory copy of its cache entry, or None
    cache,      \* the shared cache: per built-in and account, a Stamp or None
    missed      \* ghost: idle accounts that the last Open or Manual left idle

vars == <<now, open, ever, signed, fetch, lastStart, failedAt, failed, owed, entry, cache, missed>>

Newer(x, y) ==
    IF x = None THEN y
    ELSE IF y = None THEN x
    ELSE IF y.at >= x.at THEN y ELSE x

\* At least n ticks have passed since t.
Since(t, n) == IF t = None THEN TRUE ELSE now - t >= n

Status(p, a) ==
    IF fetch[p][a] # {} THEN "fetching"
    ELSE IF failed[p][a] THEN "failed"
    ELSE "ready"

\* What the reader shows for account a: the signed-in account, its cache
\* entry with its fetch time, and its status. Every snapshot reads the cache
\* file again and keeps the newer of it and the copy in memory.
Row(p, a) ==
    IF ~open[p] \/ signed[p][a] = 0 \/ (Variant = "current" /\ a # Active)
    THEN Hidden
    ELSE [n |-> signed[p][a],
          stamp |-> Newer(entry[p][a], cache[a][signed[p][a]]),
          status |-> Status(p, a)]

TypeOK ==
    /\ now \in Times
    /\ open \in [Procs -> BOOLEAN]
    /\ ever \in [Procs -> BOOLEAN]
    /\ signed \in [Procs -> [BuiltIn -> 0..N]]
    /\ fetch \in [Procs -> [Accts -> SUBSET Fetch]]
    /\ lastStart \in [Procs -> [BuiltIn -> Opt(Times)]]
    /\ failedAt \in [Procs -> [BuiltIn -> Opt(Times)]]
    /\ failed \in [Procs -> [BuiltIn -> BOOLEAN]]
    /\ owed \in [Procs -> [BuiltIn -> BOOLEAN]]
    /\ entry \in [Procs -> [BuiltIn -> Opt(Stamp)]]
    /\ cache \in [BuiltIn -> [1..N -> Opt(Stamp)]]
    /\ missed \in SUBSET (Procs \X BuiltIn)

Init ==
    /\ now = 0
    /\ open = [p \in Procs |-> FALSE]
    /\ ever = [p \in Procs |-> FALSE]
    /\ signed = [p \in Procs |-> [a \in BuiltIn |-> 0]]
    /\ fetch = [p \in Procs |-> [a \in Accts |-> {}]]
    /\ lastStart = [p \in Procs |-> [a \in BuiltIn |-> None]]
    /\ failedAt = [p \in Procs |-> [a \in BuiltIn |-> None]]
    /\ failed = [p \in Procs |-> [a \in BuiltIn |-> FALSE]]
    /\ owed = [p \in Procs |-> [a \in BuiltIn |-> FALSE]]
    /\ entry = [p \in Procs |-> [a \in BuiltIn |-> None]]
    /\ cache = [a \in BuiltIn |-> [n \in 1..N |-> None]]
    /\ missed = {}

\* `early`: started inside the floor by something other than Ctrl+R.
NewFetch(n, manual, floor) ==
    [n |-> n, at |-> now, cancelled |-> FALSE, early |-> ~manual /\ ~floor]

\* Which of the ready accounts a step starts: all of them, or in the serial
\* design at most one, and only while nothing else of the process runs.
Starting(p, ready) ==
    IF Variant = "serial"
    THEN IF ready = {} \/ \E a \in BuiltIn : fetch[p][a] # {}
         THEN {}
         ELSE {CHOOSE a \in ready : TRUE}
    ELSE ready

\* The host opens the reader with the sign-ins c it found now. An account
\* whose sign-in changed starts over: its floor, failure and copy of the
\* cache are the new sign-in's, and its first fetch is owed until it starts.
\* A dropped sign-in cancels its fetch. Then every account whose floor is
\* clear starts a fetch.
Open(p, c) ==
    LET changed(a) == c[a] # signed[p][a]
        ls(a) == IF changed(a) THEN None ELSE lastStart[p][a]
        fa(a) == IF changed(a) THEN None ELSE failedAt[p][a]
        fe(a) == IF changed(a) /\ c[a] = 0
                 THEN {[f EXCEPT !.cancelled = TRUE] : f \in fetch[p][a]}
                 ELSE fetch[p][a]
        en(a) == IF c[a] = 0 THEN None
                 ELSE IF changed(a) /\ Variant # "keep-entry-on-switch"
                 THEN cache[a][c[a]]
                 ELSE Newer(entry[p][a], cache[a][c[a]])
        clear(a) == fe(a) = {} /\ Since(ls(a), FLOOR) /\ Since(fa(a), FLOOR)
        reads == IF Variant = "current" THEN {Active} ELSE BuiltIn
        ready == {a \in reads : c[a] # 0 /\ clear(a)}
        starts == Starting(p, ready)
    IN /\ open' = [open EXCEPT ![p] = TRUE]
       /\ ever' = [ever EXCEPT ![p] = TRUE]
       /\ signed' = [signed EXCEPT ![p] = c]
       /\ fetch' = [fetch EXCEPT ![p] =
                      [a \in Accts |->
                          IF a \in starts THEN {NewFetch(c[a], FALSE, TRUE)}
                          ELSE IF a \in Configured
                          THEN IF Variant = "probe-configured"
                               THEN {NewFetch(0, FALSE, TRUE)}
                               ELSE fetch[p][a]
                          ELSE fe(a)]]
       /\ lastStart' = [lastStart EXCEPT ![p] = [a \in BuiltIn |-> IF a \in starts THEN now ELSE ls(a)]]
       /\ failedAt' = [failedAt EXCEPT ![p] = [a \in BuiltIn |-> fa(a)]]
       /\ failed' = [failed EXCEPT ![p] = [a \in BuiltIn |-> IF changed(a) THEN FALSE ELSE failed[p][a]]]
       /\ owed' = [owed EXCEPT ![p] =
                     [a \in BuiltIn |->
                         IF a \in starts \/ c[a] = 0 THEN FALSE
                         ELSE IF changed(a) THEN TRUE
                         ELSE owed[p][a]]]
       /\ entry' = [entry EXCEPT ![p] = [a \in BuiltIn |-> en(a)]]
       /\ missed' = {<<p, a>> : a \in ready \ starts}
       /\ UNCHANGED <<now, cache>>

Close(p) ==
    /\ open[p]
    /\ open' = [open EXCEPT ![p] = FALSE]
    /\ missed' = {}
    /\ UNCHANGED <<now, ever, signed, fetch, lastStart, failedAt, failed, owed, entry, cache>>

FloorClear(p, a) ==
    /\ fetch[p][a] = {}
    /\ Since(lastStart[p][a], FLOOR)
    /\ Since(failedAt[p][a], FLOOR)

\* Ctrl+R: every connected account with no fetch in flight starts one; the
\* floor never holds it.
Manual(p) ==
    LET idle == {a \in BuiltIn : signed[p][a] # 0 /\ fetch[p][a] = {}}
        ready == IF Variant = "manual-overlap"
                 THEN {a \in BuiltIn : signed[p][a] # 0}
                 ELSE idle
        starts == Starting(p, ready)
    IN /\ open[p]
       /\ idle # {}
       /\ fetch' = [fetch EXCEPT ![p] =
                      [a \in Accts |->
                          IF a \in starts
                          THEN fetch[p][a] \cup {NewFetch(signed[p][a], TRUE, FloorClear(p, a))}
                          ELSE fetch[p][a]]]
       /\ lastStart' = [lastStart EXCEPT ![p] = [a \in BuiltIn |-> IF a \in starts THEN now ELSE lastStart[p][a]]]
       /\ owed' = [owed EXCEPT ![p] = [a \in BuiltIn |-> IF a \in starts THEN FALSE ELSE owed[p][a]]]
       /\ missed' = {<<p, a>> : a \in idle \ starts}
       /\ UNCHANGED <<now, open, ever, signed, failedAt, failed, entry, cache>>

\* The reader's tick while open: an account's owed first fetch, and the
\* 15-minute refresh, each held by the floor.
Poll(p) ==
    LET floorOk(a) == IF Variant = "timer-skips-floor"
                      THEN fetch[p][a] = {} /\ Since(lastStart[p][a], FLOOR)
                      ELSE FloorClear(p, a)
        due == {a \in BuiltIn :
                   /\ signed[p][a] # 0
                   /\ floorOk(a)
                   /\ \/ owed[p][a]
                      \/ lastStart[p][a] # None /\ Since(lastStart[p][a], TIMER)}
    IN /\ open[p]
       /\ due # {}
       /\ fetch' = [fetch EXCEPT ![p] =
                      [a \in Accts |->
                          IF a \in due THEN {NewFetch(signed[p][a], FALSE, FloorClear(p, a))}
                          ELSE fetch[p][a]]]
       /\ lastStart' = [lastStart EXCEPT ![p] = [a \in BuiltIn |-> IF a \in due THEN now ELSE lastStart[p][a]]]
       /\ owed' = [owed EXCEPT ![p] = [a \in BuiltIn |-> IF a \in due THEN FALSE ELSE owed[p][a]]]
       /\ missed' = {}
       /\ UNCHANGED <<now, open, ever, signed, failedAt, failed, entry, cache>>

\* A planted defect: a fetch before the reader was ever opened.
Warm(p, a) ==
    /\ Variant = "startup-fetch"
    /\ ~ever[p]
    /\ fetch[p][a] = {}
    /\ fetch' = [fetch EXCEPT ![p][a] = {NewFetch(1, FALSE, TRUE)}]
    /\ missed' = {}
    /\ UNCHANGED <<now, open, ever, signed, lastStart, failedAt, failed, owed, entry, cache>>

\* A fetch answers. It merges into its own sign-in's cache entry, under the
\* cache lock, keeping the newer part. The reader takes the result only when
\* the account is still signed in to that sign-in.
Complete(p, a) ==
    \E f \in fetch[p][a] :
        /\ a \in BuiltIn
        /\ fetch' = [fetch EXCEPT ![p][a] = @ \ {f}]
        /\ missed' = {}
        /\ IF f.cancelled
           THEN UNCHANGED <<now, open, ever, signed, lastStart, failedAt, failed, owed, entry, cache>>
           ELSE LET current == f.n = signed[p][a]
                    target == IF Variant = "store-under-current" /\ signed[p][a] # 0
                              THEN signed[p][a] ELSE f.n
                    held == IF current THEN entry[p][a] ELSE None
                    merged == Newer(Newer(cache[a][target], held), [owner |-> f.n, at |-> f.at])
                    takes == current \/ (Variant = "install-any" /\ signed[p][a] # 0)
                IN /\ cache' = [cache EXCEPT ![a][target] = merged]
                   /\ entry' = IF takes THEN [entry EXCEPT ![p][a] = merged] ELSE entry
                   /\ failed' = IF current THEN [failed EXCEPT ![p][a] = FALSE] ELSE failed
                   /\ owed' = IF current THEN [owed EXCEPT ![p][a] = FALSE] ELSE owed
                   /\ failedAt' = [failedAt EXCEPT ![p][a] = None]
                   /\ UNCHANGED <<now, open, ever, signed, lastStart>>

\* A fetch fails: no answer in time, a refusal, or a report fx cannot read.
\* Nothing is stored; the account keeps its last report and its fetch time.
Fail(p, a) ==
    \E f \in fetch[p][a] :
        /\ Hostile
        /\ a \in BuiltIn
        /\ ~f.cancelled
        /\ fetch' = [fetch EXCEPT ![p][a] = @ \ {f}]
        /\ missed' = {}
        /\ IF f.n = signed[p][a]
           THEN /\ failedAt' = [failedAt EXCEPT ![p][a] = now]
                /\ failed' = [failed EXCEPT ![p][a] = TRUE]
                /\ owed' = [owed EXCEPT ![p][a] = FALSE]
           ELSE UNCHANGED <<failedAt, failed, owed>>
        /\ UNCHANGED <<now, open, ever, signed, lastStart, entry, cache>>

Tick ==
    /\ now < MAXT
    /\ now' = now + 1
    /\ missed' = {}
    /\ UNCHANGED <<open, ever, signed, fetch, lastStart, failedAt, failed, owed, entry, cache>>

Connections == [BuiltIn -> UNION {Who(a) : a \in BuiltIn}]
Choices == {c \in Connections : \A a \in BuiltIn : c[a] \in Who(a)}

\* One named step per kind of action, so a state graph's edges say which.
OpenStep ==
    \E p \in Procs, c \in Choices : (Hostile \/ ~ever[p] \/ c = signed[p]) /\ Open(p, c)
CloseStep == \E p \in Procs : Close(p)
ManualStep == \E p \in Procs : Manual(p)
PollStep == \E p \in Procs : Poll(p)
CompleteStep == \E p \in Procs, a \in Accts : Complete(p, a)
FailStep == \E p \in Procs, a \in Accts : Fail(p, a)
WarmStep == \E p \in Procs, a \in Accts : Warm(p, a)

Next ==
    \/ Tick
    \/ OpenStep
    \/ CloseStep
    \/ ManualStep
    \/ PollStep
    \/ CompleteStep
    \/ FailStep
    \/ WarmStep

Spec == Init /\ [][Next]_vars

---------------------------------------------------------------------------
(* Requirements.                                                           *)

\* Each account runs at most one fetch, a manual retry too.
OneFetchPerAccount == \A p \in Procs, a \in Accts : Cardinality(fetch[p][a]) <= 1

\* Configured connections stay listed but are never probed.
ConfiguredNeverFetched == \A p \in Procs, c \in Configured : fetch[p][c] = {}

\* Nothing fetches at startup: only an opened reader does.
NoFetchBeforeOpen == \A p \in Procs, a \in Accts : fetch[p][a] # {} => ever[p]

\* Only Ctrl+R starts a fetch inside an account's floor.
FloorOrManual ==
    \A p \in Procs, a \in Accts : \A f \in fetch[p][a] : ~f.early

\* A cache entry holds only its own sign-in's report, whichever process
\* wrote it.
CacheOwned ==
    \A a \in BuiltIn, n \in 1..N : cache[a][n] # None => cache[a][n].owner = n

\* A row shows a report and its fetch time only for the account it is
\* signed in to.
StampOwnIdentity ==
    \A p \in Procs, a \in BuiltIn :
        Row(p, a).stamp # None => Row(p, a).stamp.owner = Row(p, a).n

\* A fetch that is stalled or failing never holds another account's fetch.
RefreshReachesEveryIdle == missed = {}

\* An open reader lists every connected built-in account.
AllConnectedShown ==
    \A p \in Procs, a \in BuiltIn :
        open[p] /\ signed[p][a] # 0 => Row(p, a) # Hidden

\* Fetches start only with the reader open.
FetchStartsOpen ==
    [][\A p \in Procs, a \in Accts :
         fetch'[p][a] \ fetch[p][a] # {} => open'[p] \/ Variant = "startup-fetch"]_vars

\* No cache entry moves back to an older report.
CacheNeverRegresses ==
    [][\A a \in BuiltIn, n \in 1..N :
         cache[a][n] # None => cache'[a][n] # None /\ cache'[a][n].at >= cache[a][n].at]_vars
=============================================================================
