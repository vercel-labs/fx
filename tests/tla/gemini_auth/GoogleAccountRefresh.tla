---- MODULE GoogleAccountRefresh ----
\* Which Google account fx refreshes, saves, and makes active while other fx
\* processes sign in other accounts, all under google-auth.lock
\* (src/core/auth/google_session.zig Record). A refresher starts with a load
\* that holds no account yet (google_oauth.loadAccess with no expected
\* account, from fx ask's startup): it takes the lock, holds the account
\* active under it (cli_ask.zig sets ctx.account_id from that read), and may
\* redeem that account's refresh token and save it. From then on it holds the
\* login of that account (`expected`, auth_runtime.refreshCredentialForAccount's
\* expected_account_id), and after a 401 it refreshes under the lock
\* (google_oauth.loadAccess, deciding through
\* google_refresh.decideForAccount); it redeems the refresh token of the
\* active account it read inside the lock and saves it. A sign-in
\* (google_oauth.saveSignIn) adds its account under the lock and makes it
\* active. Any process can be killed; each save replaces the file in one
\* atomic step.
\*
\* Rules:
\*   NoForeignRedeem     a refresher never sends the refresh token of an
\*                       account other than the one it holds
\*   NoLostAccount       every account a sign-in saved stays saved
\*   ActiveOnlyBySignIn  the active account is the one the newest sign-in made
\*                       active: a refresh never switches it
\*   NoSpentRefresh      no refresh token is redeemed twice, unless a refresher
\*                       died between Google's answer and its save
\*   Settles             every process that is not killed ends
\*
\* Left out: tokens' contents, DPoP nonces and token errors
\* (GeminiDpopRefresh.tla), and sign-out, which decides on the record it reads
\* inside the lock and whose choice of the next active account is its own
\* slice.

EXTENDS Naturals, FiniteSets

CONSTANTS
    Accounts,                  \* Google accounts
    InitialAccount,            \* the account saved and active at the start
    Refreshers,                \* fx processes that refresh the login they hold
    SignIns,                   \* fx processes that sign in an account, each named
                               \* by the account it signs in
    MutantDecideOutsideLock,   \* decide on the active account read before the lock
    MutantRefreshExpected,     \* refresh the expected account and make it active
    MutantSignInSavesPeek,     \* a sign-in saves the accounts read before the lock
    MutantLoadOutsideLock      \* the startup load holds the account read before the
                               \* lock and redeems the one active under it

ASSUME InitialAccount \in Accounts
ASSUME SignIns \subseteq Accounts
ASSUME Refreshers \cap Accounts = {}

SignInAccount(s) == s

None == "none"
Actors == Refreshers \cup SignIns
\* Each refresher redeems at most twice: once in its load, once after a 401.
MaxGen == 2 * Cardinality(Refreshers) + Cardinality(SignIns) + 1
Gens == 0..MaxGen

VARIABLES
    savedAccounts,   \* accounts in google-auth.json
    savedActive,     \* active_account_sub
    savedGen,        \* [Accounts -> Gens]: refresh token generation saved per account
    issuedGen,       \* [Accounts -> Gens]: newest refresh token generation Google issued
    spent,           \* refresh tokens Google already redeemed: account x generation
    lock,            \* holder of google-auth.lock
    pc,              \* each process's step
    expected,        \* [Refreshers -> account]: the login each refresher holds
    peek,            \* [Refreshers -> account]: active account read before the lock
    peekAccounts,    \* [SignIns -> accounts]: saved accounts read before the lock
    target,          \* [Refreshers -> account]: whose refresh token it redeems
    gotGen,          \* [Refreshers -> Gens]: the generation the issuer answered
    lastSignedIn,    \* the account the newest completed sign-in made active
    signedIn,        \* accounts a completed sign-in saved
    foreignRedeem,   \* a refresher redeemed another account's refresh token
    reuse,           \* Google saw a spent refresh token
    diedMidRotation  \* a refresher died between Google's answer and its save

vars == <<savedAccounts, savedActive, savedGen, issuedGen, spent, lock, pc, expected, peek,
          peekAccounts, target, gotGen, lastSignedIn, signedIn, foreignRedeem, reuse,
          diedMidRotation>>

TypeOK ==
    /\ savedAccounts \subseteq Accounts
    /\ savedActive \in Accounts \cup {None}
    /\ savedGen \in [Accounts -> Gens]
    /\ issuedGen \in [Accounts -> Gens]
    /\ spent \subseteq (Accounts \X Gens)
    /\ lock \in Actors \cup {None}
    /\ expected \in [Refreshers -> Accounts \cup {None}]
    /\ peek \in [Refreshers -> Accounts \cup {None}]
    /\ target \in [Refreshers -> Accounts \cup {None}]
    /\ gotGen \in [Refreshers -> Gens]
    /\ lastSignedIn \in Accounts

Init ==
    /\ savedAccounts = {InitialAccount}
    /\ savedActive = InitialAccount
    /\ savedGen = [a \in Accounts |-> 0]
    /\ issuedGen = [a \in Accounts |-> 0]
    /\ spent = {}
    /\ lock = None
    /\ pc = [p \in Actors |-> "start"]
    /\ expected = [r \in Refreshers |-> None]
    /\ peek = [r \in Refreshers |-> None]
    /\ peekAccounts = [s \in SignIns |-> {}]
    /\ target = [r \in Refreshers |-> None]
    /\ gotGen = [r \in Refreshers |-> 0]
    /\ lastSignedIn = InitialAccount
    /\ signedIn = {InitialAccount}
    /\ foreignRedeem = FALSE
    /\ reuse = FALSE
    /\ diedMidRotation = FALSE

Release(p) == lock' = IF lock = p THEN None ELSE lock

\* ---- refreshers ----

\* The startup load reads the active account once before it waits for the lock.
RStart(r) ==
    /\ pc[r] = "start"
    /\ peek' = [peek EXCEPT ![r] = savedActive]
    /\ pc' = [pc EXCEPT ![r] = "loadwait"]
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, issuedGen, spent, lock, expected,
                   peekAccounts, target, gotGen, lastSignedIn, signedIn, foreignRedeem, reuse>>

RLoadTakeLock(r) ==
    /\ pc[r] = "loadwait" /\ lock = None
    /\ lock' = r
    /\ pc' = [pc EXCEPT ![r] = "loading"]
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, issuedGen, spent, expected, peek,
                   peekAccounts, target, gotGen, lastSignedIn, signedIn, foreignRedeem, reuse>>

\* google_oauth.loadAccess with no expected account: the load holds the account
\* active under the lock from now on, and either adopts its live token or
\* redeems its refresh token (the model has no clock, so both can happen).
RLoad(r) ==
    /\ pc[r] = "loading"
    /\ LET held == IF MutantLoadOutsideLock THEN peek[r] ELSE savedActive
       IN /\ expected' = [expected EXCEPT ![r] = held]
          /\ \/ /\ pc' = [pc EXCEPT ![r] = "holding"]
                /\ Release(r)
                /\ UNCHANGED <<target, foreignRedeem>>
             \/ /\ target' = [target EXCEPT ![r] = savedActive]
                /\ foreignRedeem' = (foreignRedeem \/ savedActive # held)
                /\ pc' = [pc EXCEPT ![r] = "lredeeming"]
                /\ UNCHANGED lock
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, issuedGen, spent, peek, peekAccounts,
                   gotGen, lastSignedIn, signedIn, reuse>>

\* Gemini answers 401; the refresh reads the store once before it waits for the lock.
RRefresh(r) ==
    /\ pc[r] = "holding"
    /\ peek' = [peek EXCEPT ![r] = savedActive]
    /\ pc' = [pc EXCEPT ![r] = "waitlock"]
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, issuedGen, spent, lock, expected,
                   peekAccounts, target, gotGen, lastSignedIn, signedIn, foreignRedeem, reuse>>

RTakeLock(r) ==
    /\ pc[r] = "waitlock" /\ lock = None
    /\ lock' = r
    /\ pc' = [pc EXCEPT ![r] = "locked"]
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, issuedGen, spent, expected, peek,
                   peekAccounts, target, gotGen, lastSignedIn, signedIn, foreignRedeem, reuse>>

\* google_refresh.decideForAccount: refuse another account, else redeem the
\* refresh token of the account it decided on.
RDecide(r) ==
    /\ pc[r] = "locked"
    /\ LET seen == IF MutantDecideOutsideLock THEN peek[r] ELSE savedActive
           redeemed == IF MutantRefreshExpected THEN expected[r] ELSE savedActive
       IN IF seen # expected[r] /\ ~MutantRefreshExpected
            THEN /\ pc' = [pc EXCEPT ![r] = "refused"]
                 /\ Release(r)
                 /\ UNCHANGED <<target, foreignRedeem>>
            ELSE /\ target' = [target EXCEPT ![r] = redeemed]
                 /\ foreignRedeem' = (foreignRedeem \/ redeemed # expected[r])
                 /\ pc' = [pc EXCEPT ![r] = "redeeming"]
                 /\ UNCHANGED lock
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, issuedGen, spent, expected, peek,
                   peekAccounts, gotGen, lastSignedIn, signedIn, reuse>>

\* The redeem and save of the load (lredeeming, lsaving) and of a refresh
\* after a 401 (redeeming, saving) are the same code: refreshActiveAccount.
RRedeem(r) ==
    /\ pc[r] \in {"redeeming", "lredeeming"}
    /\ LET a == target[r]
           token == <<a, savedGen[a]>>
       IN /\ issuedGen[a] < MaxGen
          /\ reuse' = (reuse \/ token \in spent)
          /\ spent' = spent \cup {token}
          /\ issuedGen' = [issuedGen EXCEPT ![a] = issuedGen[a] + 1]
          /\ gotGen' = [gotGen EXCEPT ![r] = issuedGen[a] + 1]
    /\ pc' = [pc EXCEPT ![r] = IF pc[r] = "redeeming" THEN "saving" ELSE "lsaving"]
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, lock, expected, peek, peekAccounts,
                   target, lastSignedIn, signedIn, foreignRedeem>>

\* The save upserts the refreshed account as active (refreshActiveAccount).
RSave(r) ==
    /\ pc[r] \in {"saving", "lsaving"}
    /\ savedGen' = [savedGen EXCEPT ![target[r]] = gotGen[r]]
    /\ savedAccounts' = savedAccounts \cup {target[r]}
    /\ savedActive' = target[r]
    /\ pc' = [pc EXCEPT ![r] = IF pc[r] = "saving" THEN "done" ELSE "holding"]
    /\ Release(r)
    /\ UNCHANGED <<issuedGen, spent, expected, peek, peekAccounts, target, gotGen,
                   lastSignedIn, signedIn, foreignRedeem, reuse>>

RefresherStep(r) == RStart(r) \/ RLoadTakeLock(r) \/ RLoad(r) \/ RRefresh(r) \/ RTakeLock(r) \/ RDecide(r) \/ RRedeem(r) \/ RSave(r)

\* ---- sign-ins ----

SStart(s) ==
    /\ pc[s] = "start"
    /\ peekAccounts' = [peekAccounts EXCEPT ![s] = savedAccounts]
    /\ pc' = [pc EXCEPT ![s] = "waitlock"]
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, issuedGen, spent, lock, expected, peek,
                   target, gotGen, lastSignedIn, signedIn, foreignRedeem, reuse>>

STakeLock(s) ==
    /\ pc[s] = "waitlock" /\ lock = None
    /\ lock' = s
    /\ pc' = [pc EXCEPT ![s] = "locked"]
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, issuedGen, spent, expected, peek,
                   peekAccounts, target, gotGen, lastSignedIn, signedIn, foreignRedeem, reuse>>

\* The new login gets a fresh refresh token and becomes active.
SSave(s) ==
    /\ pc[s] = "locked"
    /\ LET a == SignInAccount(s)
           base == IF MutantSignInSavesPeek THEN peekAccounts[s] ELSE savedAccounts
       IN /\ issuedGen[a] < MaxGen
          /\ issuedGen' = [issuedGen EXCEPT ![a] = issuedGen[a] + 1]
          /\ savedGen' = [savedGen EXCEPT ![a] = issuedGen[a] + 1]
          /\ savedAccounts' = base \cup {a}
          /\ savedActive' = a
          /\ lastSignedIn' = a
          /\ signedIn' = signedIn \cup {a}
    /\ pc' = [pc EXCEPT ![s] = "done"]
    /\ Release(s)
    /\ UNCHANGED <<spent, expected, peek, peekAccounts, target, gotGen, foreignRedeem, reuse>>

SignInStep(s) == SStart(s) \/ STakeLock(s) \/ SSave(s)

\* kill -9 at any step: the kernel frees the lock; a save either landed or not.
Kill(p) ==
    /\ pc[p] \notin {"done", "refused", "dead"}
    /\ pc' = [pc EXCEPT ![p] = "dead"]
    /\ Release(p)
    /\ UNCHANGED <<savedAccounts, savedActive, savedGen, issuedGen, spent, expected, peek,
                   peekAccounts, target, gotGen, lastSignedIn, signedIn, foreignRedeem, reuse>>

Ended == \A p \in Actors : pc[p] \in {"done", "refused", "dead"}

Next ==
    \/ (\E r \in Refreshers : RefresherStep(r)) /\ UNCHANGED diedMidRotation
    \/ (\E s \in SignIns : SignInStep(s)) /\ UNCHANGED diedMidRotation
    \/ \E p \in Actors : Kill(p) /\ diedMidRotation' = (diedMidRotation \/ pc[p] \in {"saving", "lsaving"})
    \/ (Ended /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars
        /\ \A r \in Refreshers : WF_vars(RefresherStep(r) /\ UNCHANGED diedMidRotation)
        /\ \A s \in SignIns : WF_vars(SignInStep(s) /\ UNCHANGED diedMidRotation)

\* ---- rules ----

NoForeignRedeem == ~foreignRedeem
NoLostAccount == signedIn \subseteq savedAccounts
ActiveOnlyBySignIn == savedActive = lastSignedIn
NoSpentRefresh == reuse => diedMidRotation
Settles == <>Ended
====
