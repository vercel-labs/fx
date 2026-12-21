---- MODULE LoginRoutes ----
\* Design "A" landed as `src/core/auth/auth_vault.zig` (`AuthVault`). Design "B"
\* is the compared alternative, and design "current" is fx before the vault.
\*
\* Several agents in several fx processes, each agent with its own route: the
\* credential it must send with (the main agent on a Codex login, a subagent
\* on an AI Gateway login, another on a Google login). Every credential is a
\* saved login with a rotating refresh token, shared by the processes through
\* one store and one cross-process lock per credential (today:
\* src/core/auth/oauth_session.zig, subscription_session.zig via
\* chatgpt_session.zig and grok_session.zig, and google_session.zig, each
\* credential with its own lock file).
\*
\* Three designs:
\*   "current"  a process holds one credential at a time (App.auth in
\*              src/core/auth/auth_runtime.zig and refreshGatewayCredential in
\*              src/core/app/app_callbacks.zig, ServerState in
\*              src/acp/server.zig, AskContext in src/core/cli/cli_ask.zig, and
\*              the process-wide src/core/gateway/token_pass_team.zig). Every
\*              agent's turn takes the process's credential, and a switch by
\*              any agent changes it for all.
\*   "A"        one vault per process with one slot per credential and one
\*              refresh owner per slot. A turn takes a copy from its route's
\*              slot; a missing or refused copy makes the turn the slot's
\*              owner, or makes it wait for the owner the slot already has.
\*              The owner takes the store lock, reads the saved login inside
\*              it, and adopts or rotates.
\*   "B"        each agent keeps its own copy and refreshes it itself under
\*              the store lock. Safe, but agents in one process repeat each
\*              other's store reads.
\*
\* Rules:
\*   ExactBinding        every request carries the credential of its agent's
\*                       route at the turn's start
\*   NoSpentRefresh      the issuer sees a spent refresh token only after a
\*                       process died between redeeming one and saving the reply
\*   ClearOnlyWithCause  a saved login is gone only after a sign-out or a
\*                       definite issuer refusal
\*   SignOutSticks       after a sign-out in a process, no request from that
\*                       process carries the signed-out credential
\*   NoRedundantRead     a process reads a saved login from the store only when
\*                       it holds no live copy of that login in memory
\*   Settles             every agent that is not killed ends done, failed, or
\*                       needing sign-in
\*
\* Planted mutants (check.sh): DecideOutsideLock reads the saved login before
\* taking the lock; SignOutKeepsMemory leaves the process's copy after a
\* sign-out; ClearOnOffline deletes the login when the issuer can't be reached;
\* SignOutStopsAtDeleted keeps the process's copy when another process already
\* deleted the saved login.
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,                      \* fx processes
    Agents,                     \* agents in each process, such as {m, s}
    Creds,                      \* saved logins, one per subscription
    MainAgent,                  \* the main agent, in Agents
    MainCred,                   \* the main agent's first route, in Creds
    SubCred,                    \* every other agent's first route, in Creds
    MaxGen,                     \* bound on token generations
    MaxEnv,                     \* bound on environment events
    Design,                     \* "current", "A", or "B"
    MutantDecideOutsideLock,
    MutantSignOutKeepsMemory,
    MutantClearOnOffline,
    MutantSignOutStopsAtDeleted,
    None,                       \* model value: no holder
    Shared                      \* model value: the process's shared slot

Keys == Procs \X Agents
Slots == Procs \X (Agents \cup {Shared}) \X Creds
InitRoute == [a \in Agents |-> IF a = MainAgent THEN MainCred ELSE SubCred]
Terminal == {"done", "failed", "needs_sign_in", "dead"}
States == {"idle", "acquire", "await", "early", "lock", "decide", "save", "sending"} \cup Terminal

\* Where a turn of agent k keeps its copy of credential c.
Slot(k, c) == IF Design = "B" THEN <<k[1], k[2], c>> ELSE <<k[1], Shared, c>>

VARIABLES
    route,          \* [Keys -> Creds] the agent's chosen credential
    glob,           \* [Procs -> Creds] "current": the process's one credential
    want,           \* [Keys -> Creds] the route when the turn started
    turn,           \* [Keys -> Creds] the credential the turn sends with
    pc,             \* [Keys -> States]
    held,           \* [Keys -> 0..MaxGen] the copy the turn sends
    rej,            \* [Keys -> 0..MaxGen] the generation the provider refused
    replayed,       \* [Keys -> BOOLEAN] the one 401 replay is used
    readIn,         \* [Keys -> 0..MaxGen] the saved generation the owner read
    newGen,         \* [Keys -> 0..MaxGen] what a rotation got from the issuer
    mem,            \* [Slots -> 0..MaxGen] in-memory copies, 0 = none
    owner,          \* [Slots -> Keys \cup {None}] the slot's refresh owner
    lock,           \* [Creds -> Keys \cup {None}] the store lock's holder
    saved,          \* [Creds -> 0..MaxGen] the saved login, 0 = signed out
    issuer,         \* [Creds -> 1..MaxGen] the newest generation the issuer takes
    deadline,       \* [Creds -> BOOLEAN] the newest token is past its refresh deadline
    revoked,        \* [Creds -> BOOLEAN] the issuer revoked the grant
    offline,        \* BOOLEAN the issuer can't be reached
    signedOut,      \* [Procs -> SUBSET Creds] signed out in this process
    causes,         \* [Creds -> SUBSET {"signout", "rejected"}]
    sent,           \* set of requests [p, cred, want]
    sentAfterSignOut,
    spent,          \* the issuer saw a spent refresh token
    diedAfterRedeem,\* a process died between a redeem and its save
    redundantRead,  \* a store read while a live copy was in memory
    env

vars == <<route, glob, want, turn, pc, held, rej, replayed, readIn, newGen,
          mem, owner, lock, saved, issuer, deadline, revoked, offline, signedOut,
          causes, sent, sentAfterSignOut, spent, diedAfterRedeem, redundantRead, env>>
turnVars == <<want, turn, held, rej, replayed, readIn, newGen>>
worldVars == <<issuer, deadline, revoked, offline>>
logVars == <<sent, sentAfterSignOut, spent, diedAfterRedeem, redundantRead>>

TypeOK ==
    /\ route \in [Keys -> Creds]
    /\ glob \in [Procs -> Creds]
    /\ want \in [Keys -> Creds]
    /\ turn \in [Keys -> Creds]
    /\ pc \in [Keys -> States]
    /\ held \in [Keys -> 0..MaxGen]
    /\ rej \in [Keys -> 0..MaxGen]
    /\ replayed \in [Keys -> BOOLEAN]
    /\ readIn \in [Keys -> 0..MaxGen]
    /\ newGen \in [Keys -> 0..MaxGen]
    /\ mem \in [Slots -> 0..MaxGen]
    /\ owner \in [Slots -> Keys \cup {None}]
    /\ lock \in [Creds -> Keys \cup {None}]
    /\ saved \in [Creds -> 0..MaxGen]
    /\ issuer \in [Creds -> 1..MaxGen]
    /\ deadline \in [Creds -> BOOLEAN]
    /\ revoked \in [Creds -> BOOLEAN]
    /\ offline \in BOOLEAN
    /\ signedOut \in [Procs -> SUBSET Creds]
    /\ causes \in [Creds -> SUBSET {"signout", "rejected"}]
    /\ \A r \in sent : r.p \in Procs /\ r.cred \in Creds /\ r.want \in Creds
    /\ sentAfterSignOut \in BOOLEAN
    /\ spent \in BOOLEAN
    /\ diedAfterRedeem \in BOOLEAN
    /\ redundantRead \in BOOLEAN
    /\ env \in 0..MaxEnv

Init ==
    /\ route = [k \in Keys |-> InitRoute[k[2]]]
    /\ glob = [p \in Procs |-> MainCred]
    /\ want = [k \in Keys |-> InitRoute[k[2]]]
    /\ turn = [k \in Keys |-> InitRoute[k[2]]]
    /\ pc = [k \in Keys |-> "idle"]
    /\ held = [k \in Keys |-> 0]
    /\ rej = [k \in Keys |-> 0]
    /\ replayed = [k \in Keys |-> FALSE]
    /\ readIn = [k \in Keys |-> 0]
    /\ newGen = [k \in Keys |-> 0]
    /\ mem = [s \in Slots |-> 0]
    /\ owner = [s \in Slots |-> None]
    /\ lock = [c \in Creds |-> None]
    /\ saved = [c \in Creds |-> 1]
    /\ issuer = [c \in Creds |-> 1]
    /\ deadline = [c \in Creds |-> FALSE]
    /\ revoked = [c \in Creds |-> FALSE]
    /\ offline = FALSE
    /\ signedOut = [p \in Procs |-> {}]
    /\ causes = [c \in Creds |-> {}]
    /\ sent = {}
    /\ sentAfterSignOut = FALSE
    /\ spent = FALSE
    /\ diedAfterRedeem = FALSE
    /\ redundantRead = FALSE
    /\ env = 0

\* A store read by agent k for credential c is redundant when any slot of the
\* same process already holds the live saved login (current at the issuer, not
\* past its refresh deadline, and not revoked).
ReadIsRedundant(k, c) ==
    \E s \in Slots : s[1] = k[1] /\ s[3] = c
                     /\ mem[s] > 0 /\ mem[s] = saved[c] /\ mem[s] = issuer[c]
                     /\ ~deadline[c] /\ ~revoked[c]

Start(k) ==
    /\ pc[k] = "idle"
    /\ pc' = [pc EXCEPT ![k] = "acquire"]
    /\ want' = [want EXCEPT ![k] = route[k]]
    /\ turn' = [turn EXCEPT ![k] = IF Design = "current" THEN glob[k[1]] ELSE route[k]]
    /\ UNCHANGED <<route, glob, held, rej, replayed, readIn, newGen, mem, owner,
                   lock, saved, worldVars, signedOut, causes, logVars, env>>

Acquire(k) ==
    LET c == turn[k]
        s == Slot(k, c)
    IN /\ pc[k] = "acquire"
       /\ IF mem[s] > 0 /\ mem[s] /= rej[k]
            THEN /\ held' = [held EXCEPT ![k] = mem[s]]
                 /\ pc' = [pc EXCEPT ![k] = "sending"]
                 /\ UNCHANGED owner
          ELSE IF owner[s] = None
            THEN /\ owner' = [owner EXCEPT ![s] = k]
                 /\ pc' = [pc EXCEPT ![k] = IF MutantDecideOutsideLock THEN "early" ELSE "lock"]
                 /\ UNCHANGED held
          ELSE /\ pc' = [pc EXCEPT ![k] = "await"]
               /\ UNCHANGED <<held, owner>>
       /\ UNCHANGED <<route, glob, want, turn, rej, replayed, readIn, newGen, mem, lock,
                      saved, worldVars, signedOut, causes, logVars, env>>

\* The mutant reads the saved login before it holds the lock.
\* coverage: only MutantDecideOutsideLock runs it.
EarlyRead(k) ==
    /\ pc[k] = "early"
    /\ readIn' = [readIn EXCEPT ![k] = saved[turn[k]]]
    /\ redundantRead' = (redundantRead \/ ReadIsRedundant(k, turn[k]))
    /\ pc' = [pc EXCEPT ![k] = "lock"]
    /\ UNCHANGED <<route, glob, want, turn, held, rej, replayed, newGen, mem, owner,
                   lock, saved, worldVars, signedOut, causes, sent, sentAfterSignOut,
                   spent, diedAfterRedeem, env>>

LockTake(k) ==
    LET c == turn[k] IN
    /\ pc[k] = "lock"
    /\ lock[c] = None
    /\ lock' = [lock EXCEPT ![c] = k]
    /\ IF MutantDecideOutsideLock
         THEN UNCHANGED <<readIn, redundantRead>> \* coverage: only the mutant
         ELSE /\ readIn' = [readIn EXCEPT ![k] = saved[c]]
              /\ redundantRead' = (redundantRead \/ ReadIsRedundant(k, c))
    /\ pc' = [pc EXCEPT ![k] = "decide"]
    /\ UNCHANGED <<route, glob, want, turn, held, rej, replayed, newGen, mem, owner,
                   saved, worldVars, signedOut, causes, sent, sentAfterSignOut, spent,
                   diedAfterRedeem, env>>

\* The owner leaves the lock and the slot, with the slot holding v.
\* coverage: TLC counts its parts where each action calls it, so they read 0
\* for the call in Decide's out-of-generations branch, which no behavior reaches.
Release(k, v, next) ==
    LET c == turn[k]
        s == Slot(k, c)
    IN /\ lock' = [lock EXCEPT ![c] = None]
       /\ owner' = [owner EXCEPT ![s] = None]
       /\ mem' = [mem EXCEPT ![s] = v]
       /\ pc' = [pc EXCEPT ![k] = next]

Decide(k) ==
    LET c == turn[k]
        r == readIn[k]
    IN /\ pc[k] = "decide"
       /\ \/ \* Signed out: nothing to send with.
             /\ r = 0
             /\ Release(k, 0, "needs_sign_in")
             /\ UNCHANGED <<held, newGen, saved, issuer, deadline, causes, spent>>
          \/ \* Another process already saved a newer live login: adopt it.
             /\ r > 0 /\ r /= rej[k] /\ ~deadline[c]
             /\ held' = [held EXCEPT ![k] = r]
             /\ Release(k, r, "sending")
             /\ UNCHANGED <<newGen, saved, issuer, deadline, causes, spent>>
          \/ \* Rotate, but the issuer can't be reached: keep the login.
             /\ r > 0 /\ (r = rej[k] \/ deadline[c]) /\ offline
             /\ Release(k, mem[Slot(k, c)], "failed")
             /\ IF MutantClearOnOffline
                  THEN saved' = [saved EXCEPT ![c] = 0] \* coverage: only the mutant
                  ELSE UNCHANGED saved
             /\ UNCHANGED <<held, newGen, issuer, deadline, causes, spent>>
          \/ \* Rotate, and the issuer refuses: revoked, or a spent refresh token.
             /\ r > 0 /\ (r = rej[k] \/ deadline[c]) /\ ~offline
             /\ (revoked[c] \/ r < issuer[c])
             /\ spent' = (spent \/ r < issuer[c])
             /\ saved' = [saved EXCEPT ![c] = 0]
             /\ causes' = [causes EXCEPT ![c] = @ \cup {"rejected"}]
             /\ Release(k, 0, "needs_sign_in")
             /\ UNCHANGED <<held, newGen, issuer, deadline>>
          \/ \* Rotate: the issuer redeems the refresh token and answers.
             /\ r > 0 /\ (r = rej[k] \/ deadline[c]) /\ ~offline
             /\ ~revoked[c] /\ r = issuer[c] /\ r < MaxGen
             /\ issuer' = [issuer EXCEPT ![c] = r + 1]
             /\ deadline' = [deadline EXCEPT ![c] = FALSE]
             /\ newGen' = [newGen EXCEPT ![k] = r + 1]
             /\ pc' = [pc EXCEPT ![k] = "save"]
             /\ UNCHANGED <<held, lock, owner, mem, saved, causes, spent>>
          \/ \* Out of generations: stop (a bound of the model, not of fx).
             /\ r > 0 /\ (r = rej[k] \/ deadline[c]) /\ ~offline
             /\ ~revoked[c] /\ r = issuer[c] /\ r = MaxGen
             /\ Release(k, mem[Slot(k, c)], "failed")
             /\ UNCHANGED <<held, newGen, saved, issuer, deadline, causes, spent>> \* coverage: MaxEnv = 2 never uses up MaxGen
       /\ UNCHANGED <<route, glob, want, turn, rej, replayed, readIn, revoked, offline,
                      signedOut, sent, sentAfterSignOut, diedAfterRedeem, redundantRead, env>>

Save(k) ==
    LET c == turn[k] IN
    /\ pc[k] = "save"
    /\ saved' = [saved EXCEPT ![c] = newGen[k]]
    /\ held' = [held EXCEPT ![k] = newGen[k]]
    /\ Release(k, newGen[k], "sending")
    /\ UNCHANGED <<route, glob, want, turn, rej, replayed, readIn, newGen, worldVars,
                   signedOut, causes, logVars, env>>

Await(k) ==
    /\ pc[k] = "await"
    /\ owner[Slot(k, turn[k])] = None
    /\ pc' = [pc EXCEPT ![k] = "acquire"]
    /\ UNCHANGED <<route, glob, turnVars, mem, owner, lock, saved, worldVars, signedOut,
                   causes, logVars, env>>

Send(k) ==
    LET c == turn[k]
        p == k[1]
        dropped == c \in signedOut[p] /\ mem[Slot(k, c)] /= held[k]
        accepted == held[k] = issuer[c] /\ ~deadline[c] /\ ~revoked[c]
    IN /\ pc[k] = "sending"
       /\ IF dropped
            THEN \* The process signed out of this credential: the copy is dropped.
                 /\ pc' = [pc EXCEPT ![k] = "needs_sign_in"]
                 /\ UNCHANGED <<sent, sentAfterSignOut, rej, replayed>>
            ELSE /\ sent' = sent \cup {[p |-> p, cred |-> c, want |-> want[k]]}
                 /\ sentAfterSignOut' = (sentAfterSignOut \/ c \in signedOut[p])
                 /\ IF accepted
                      THEN /\ pc' = [pc EXCEPT ![k] = "done"]
                           /\ UNCHANGED <<rej, replayed>>
                    ELSE IF replayed[k]
                      THEN /\ pc' = [pc EXCEPT ![k] = "failed"]
                           /\ UNCHANGED <<rej, replayed>>
                    ELSE /\ replayed' = [replayed EXCEPT ![k] = TRUE]
                         /\ rej' = [rej EXCEPT ![k] = held[k]]
                         /\ pc' = [pc EXCEPT ![k] = "acquire"]
       /\ UNCHANGED <<route, glob, want, turn, held, readIn, newGen, mem, owner, lock,
                      saved, worldVars, signedOut, causes, spent, diedAfterRedeem,
                      redundantRead, env>>

\* The person points one idle agent at another credential.
SwitchRoute(k, c) ==
    /\ env < MaxEnv
    /\ pc[k] = "idle"
    /\ c /= route[k]
    /\ route' = [route EXCEPT ![k] = c]
    /\ glob' = IF Design = "current" THEN [glob EXCEPT ![k[1]] = c] ELSE glob
    /\ env' = env + 1
    /\ UNCHANGED <<want, turn, pc, held, rej, replayed, readIn, newGen, mem, owner,
                   lock, saved, worldVars, signedOut, causes, logVars>>

\* The person signs out of c in process p: under the lock, delete the saved
\* login, drop the process's copies, and revoke the grant. A process that still
\* holds a copy signs out also after another process deleted the saved login.
SignOut(p, c) ==
    /\ env < MaxEnv
    /\ lock[c] = None
    /\ saved[c] > 0 \/ \E s \in Slots : s[1] = p /\ s[3] = c /\ mem[s] > 0
    /\ saved' = [saved EXCEPT ![c] = 0]
    /\ causes' = [causes EXCEPT ![c] = @ \cup {"signout"}]
    /\ revoked' = [revoked EXCEPT ![c] = TRUE]
    /\ signedOut' = [signedOut EXCEPT ![p] = @ \cup {c}]
    /\ mem' = IF MutantSignOutKeepsMemory \/ (MutantSignOutStopsAtDeleted /\ saved[c] = 0) THEN mem
              ELSE [s \in Slots |-> IF s[1] = p /\ s[3] = c THEN 0 ELSE mem[s]]
    /\ env' = env + 1
    /\ UNCHANGED <<route, glob, turnVars, pc, owner, lock, issuer, deadline, offline,
                   logVars>>

Crash(p) ==
    /\ env < MaxEnv
    /\ \E a \in Agents : pc[<<p, a>>] \notin Terminal
    /\ diedAfterRedeem' = (diedAfterRedeem \/ \E a \in Agents : pc[<<p, a>>] = "save")
    /\ pc' = [k \in Keys |-> IF k[1] = p THEN "dead" ELSE pc[k]]
    /\ lock' = [c \in Creds |-> IF lock[c] /= None /\ lock[c][1] = p THEN None ELSE lock[c]]
    /\ owner' = [s \in Slots |-> IF s[1] = p THEN None ELSE owner[s]]
    /\ mem' = [s \in Slots |-> IF s[1] = p THEN 0 ELSE mem[s]]
    /\ env' = env + 1
    /\ UNCHANGED <<route, glob, turnVars, saved, worldVars, signedOut, causes, sent,
                   sentAfterSignOut, spent, redundantRead>>

Expire(c) ==
    /\ env < MaxEnv /\ ~deadline[c]
    /\ deadline' = [deadline EXCEPT ![c] = TRUE]
    /\ env' = env + 1
    /\ UNCHANGED <<route, glob, turnVars, pc, mem, owner, lock, saved, issuer, revoked,
                   offline, signedOut, causes, logVars>>

Revoke(c) ==
    /\ env < MaxEnv /\ ~revoked[c]
    /\ revoked' = [revoked EXCEPT ![c] = TRUE]
    /\ env' = env + 1
    /\ UNCHANGED <<route, glob, turnVars, pc, mem, owner, lock, saved, issuer, deadline,
                   offline, signedOut, causes, logVars>>

ToggleOffline ==
    /\ env < MaxEnv
    /\ offline' = ~offline
    /\ env' = env + 1
    /\ UNCHANGED <<route, glob, turnVars, pc, mem, owner, lock, saved, issuer, deadline,
                   revoked, signedOut, causes, logVars>>

AgentStep(k) ==
    Start(k) \/ Acquire(k) \/ EarlyRead(k) \/ LockTake(k) \/ Decide(k) \/ Save(k)
    \/ Await(k) \/ Send(k)

EnvStep ==
    \/ \E k \in Keys, c \in Creds : SwitchRoute(k, c)
    \/ \E p \in Procs, c \in Creds : SignOut(p, c)
    \/ \E p \in Procs : Crash(p)
    \/ \E c \in Creds : Expire(c) \/ Revoke(c)
    \/ ToggleOffline

\* Every agent has ended: the run stays where it is.
Finished == (\A k \in Keys : pc[k] \in Terminal) /\ UNCHANGED vars

Next == (\E k \in Keys : AgentStep(k)) \/ EnvStep \/ Finished

Fairness ==
    \A k \in Keys :
        /\ WF_vars(Start(k) \/ Acquire(k) \/ EarlyRead(k) \/ Decide(k) \/ Save(k)
                   \/ Await(k) \/ Send(k))
        /\ SF_vars(LockTake(k))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Rules ----

ExactBinding == \A r \in sent : r.cred = r.want

NoSpentRefresh == spent => diedAfterRedeem

ClearOnlyWithCause == \A c \in Creds : saved[c] = 0 => causes[c] /= {}

SignOutSticks == ~sentAfterSignOut

NoRedundantRead == ~redundantRead

Settles == <>[](\A k \in Keys : pc[k] \in Terminal)

====
