---- MODULE GoogleAccountRefreshTrace ----
\* One real run of fx processes that refresh the Google account they hold
\* while another fx signs in another account, checked against the rules of
\* GoogleAccountRefresh.tla. tests/tla/drivers/gemini_auth/account.test.ts
\* writes TraceObs.tla from the ordered log of what the harness and the fake
\* Google server saw:
\*   start {p, account}      p loaded the login of `account` and holds it
\*   token_req {p, account}  p sent POST /token with `account`'s refresh token;
\*                           from a p that holds no account yet, this is its
\*                           startup load, which takes the account active
\*                           under the lock and holds it from then on
\*   signed_in {account}     a sign-in of `account` completed: saved and active
\*   signed_out {account}    a sign-out removed `account`; when it was active,
\*                           no account is active until the next sign-in
\*   final {accounts, active} the saved file at the end of the run
\* TLC walks the log once; each rule is an invariant of that walk.
EXTENDS Naturals, Sequences, TraceObs

VARIABLES i, holds, lastActive, signedIn, foreign, lost, swapped

vars == <<i, holds, lastActive, signedIn, foreign, lost, swapped>>

TraceInit ==
    /\ i = 0
    /\ holds = [p \in ObsProcs |-> "none"]
    /\ lastActive = ObsInitialAccount
    /\ signedIn = {ObsInitialAccount}
    /\ foreign = FALSE
    /\ lost = FALSE
    /\ swapped = FALSE

Ev == ObsTrace[i + 1]

Start ==
    /\ Ev.event = "start"
    /\ holds' = [holds EXCEPT ![Ev.data.p] = Ev.data.account]
    /\ UNCHANGED <<lastActive, signedIn, foreign, lost, swapped>>

TokenReq ==
    /\ Ev.event = "token_req"
    /\ IF holds[Ev.data.p] = "none"
         THEN /\ holds' = [holds EXCEPT ![Ev.data.p] = Ev.data.account]
              /\ foreign' = (foreign \/ Ev.data.account # lastActive)
         ELSE /\ foreign' = (foreign \/ Ev.data.account # holds[Ev.data.p])
              /\ UNCHANGED holds
    /\ UNCHANGED <<lastActive, signedIn, lost, swapped>>

SignedOut ==
    /\ Ev.event = "signed_out"
    /\ signedIn' = signedIn \ {Ev.data.account}
    /\ lastActive' = IF lastActive = Ev.data.account THEN "none" ELSE lastActive
    /\ UNCHANGED <<holds, foreign, lost, swapped>>

SignedIn ==
    /\ Ev.event = "signed_in"
    /\ lastActive' = Ev.data.account
    /\ signedIn' = signedIn \cup {Ev.data.account}
    /\ UNCHANGED <<holds, foreign, lost, swapped>>

Final ==
    /\ Ev.event = "final"
    /\ lost' = ~(signedIn \subseteq Ev.data.accounts)
    /\ swapped' = (Ev.data.active # lastActive)
    /\ UNCHANGED <<holds, lastActive, signedIn, foreign>>

TraceNext ==
    /\ i < Len(ObsTrace)
    /\ i' = i + 1
    /\ (Start \/ TokenReq \/ SignedIn \/ SignedOut \/ Final)

\* GoogleAccountRefresh.tla's rules on the run.
NoForeignRedeem == ~foreign
NoLostAccount == ~lost
ActiveOnlyByPick == ~swapped
\* Every record was one the walk knows.
Consumed == (i < Len(ObsTrace)) => ENABLED TraceNext
====
