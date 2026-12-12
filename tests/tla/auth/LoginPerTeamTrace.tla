---- MODULE LoginPerTeamTrace ----
\* Real runs of fx processes on one profile with logins kept per key, checked
\* against LoginPerTeam.tla's design "B". tests/tla/drivers/auth/
\* login-per-team.test.ts writes TraceObs.tla (ObsTrace, ObsProcs: the chats,
\* ObsProcOf: chat -> its fx process, ObsKeys, ObsCreds, ObsAccounts,
\* ObsAcctOf: key -> account or "none", ObsFams) from
\* one ordered log of what its fake issuer and gateway saw,
\* what it read in the store files, and what it did and saw on the screens.
\* A login is its family and generation: the issuer names every token it
\* makes by them.
\*   oldsignin {k, fam, gen}  the harness wrote ~/.fx/auth.json as an old fx
\*   start {p}                chat p started on the profile: an fx process, or
\*                            an instance of one (FX_TEST_INSTANCES)
\*   resume {p, k}            chat p resumed a session saved on key k (/resume)
\*   signin {k, fam, acct}    `fx login vercel` started; the issuer grants login
\*                            <<fam, 0>> to it, of account acct ("none" when its
\*                            answer names none), and fx saves it for key k
\*   pick {p, k, fam}         p's chat picked key k's team on its working login
\*                            of family fam (`/login`, the team column)
\*   signed {k, code}         that `fx login` or pick ended with code
\*   send {p, k, fam, gen}    p sent a model request for team k (its team
\*                            header) with login <<fam, gen>>
\*   answer {p, ok}           the gateway took it, or answered 401
\*   revoke {k, fam, gen}     the gateway stops taking that access token
\*   redeem {k, fam, gen}     a refresh presented that login's refresh token
\*   issue {k, fam, gen}      the issuer rotated the login to <<fam, gen>>
\*   refuse {k, fam, gen}     the issuer refused it and revoked the family
\*   wait {p}                 p's screen shows "Sign-in expired"
\*   nowait {p}               p's request failed but its screen never waited
\*   noanswer {p}             p's request got no answer by the harness deadline
\*   store {entries, creds, index, last, legacy}
\*                            the store files: each ~/.fx/logins/<k>.json
\*                            entry's credential id [k, cred], each
\*                            ~/.fx/credentials/<c>.json credential's login
\*                            [c, fam, gen], ~/.fx/logins.json's keys and last
\*                            ("" for none), and ~/.fx/auth.json's login (k =
\*                            "none" for none). The driver reads them after
\*                            each step, and before it logs each send and
\*                            redeem, so a send sees the store its fx read.
\*
\* The run's state maps onto LoginPerTeam's variables with Design = "B" (M
\* below): entries and credentials as read; a key is `<account>.<team>` once
\* fx knows the account, whose credential is named by the account, and every
\* other credential is one of its own (OwnIds). A credential whose login the issuer refused,
\* while it is gone or still holds that login, is "ended", and a key whose
\* entry went with it still points at it and stays in the index (fx retires a
\* refused login, as before; the ended fact is still design). A chat's key
\* is the team of its last send; its chosen key is the index's last when it
\* first sent, or the key its resume or pick named. Chats of one process
\* (ObsProcOf) each keep their own key; a key is wanted once its sign-in
\* or the old record's move is saved. LoginPerTeam's rules are checked on
\* every mapped state:
\*   NoLostLogin, NoSilentMove, NoSpentRefresh, NoStuckChat
\* and each step on what design B's writers and chats may do:
\*   StoreStepB          a credential changes only to a login someone made,
\*                       never back within a family, to a new family only of
\*                       its account, or for one of its own from a sign-in,
\*                       pick, or old record of each key whose entry names
\*                       it, and goes only when it was refused or no entry
\*                       uses it; an entry points
\*                       only at a credential holding its team's sign-in or
\*                       its old record, or keeps its credential, and goes
\*                       only with a refused login; a key joins the index
\*                       only with its entry (LoginPerTeam CommitKeyed)
\*   OldRecordOnlyOldFx  only an old fx writes ~/.fx/auth.json; a new fx only
\*                       deletes it once its login is in the key's credential
\*   MoveOldRecord       once a new fx sent while the old record held a login,
\*                       the record is moved
\*   BindLast            a chat starts on the index's last key
\*   SendOwnEntry        a chat sends the login of its own entry's credential,
\*                       or an older one of that family
\*   RedeemSaved         a renewal presents a saved credential's login
\*   SendKnownToken      fx sends only logins the issuer or the harness made
\*   WaitOnOwnKey        a chat waits only while its own key is not live
\*                       (LoginPerTeam Stop)
\*   WaitsForSignIn      a chat whose key ended waits instead of ending
\*   WakeOnOwnKey        a waiting chat goes on only once its own key is live
\*                       (LoginPerTeam Watch)
\*   SignInReachesAll    a chat whose key is live gets its answer
\*                       (LoginPerTeam SignInReachesAll)
\*   SignInSaves         `fx login` ends with status 0, and the store read
\*                       after it shows its login in its key's credential
\*   NoUnusedCredential  the store read after a sign-in or a pick ended shows
\*                       no credential that no entry names but a refused one:
\*                       a new sign-in or a move drops the key's earlier
\*                       credential, so no spare copy of a token stays
EXTENDS Integers, Sequences, FiniteSets, TraceObs

None == "none"
Absent == [st |-> "absent", fam |-> 0, gen |-> 0]
NoLegacy == [k |-> None, fam |-> 0, gen |-> 0]
NotEnded == [on |-> FALSE, fam |-> 0, gen |-> 0]
EntryNone == [cred |-> None, limited |-> FALSE]
AnyKey == CHOOSE k \in ObsKeys : TRUE

VARIABLES
    i,          \* records taken
    bad,        \* rules broken so far
    firstBad,   \* the first record after which a rule was broken (0: none)
    entries,    \* key -> the credential id its entry names, or None
    creds,      \* credential -> its login [st, fam, gen], or Absent
    ended,      \* credential -> the refused login it maps to "ended", or NotEnded
    endedKey,   \* key -> the ended credential its retired entry named, or None
    idx,        \* the keys ~/.fx/logins.json lists
    last,       \* its last key, "" for none
    legacy,     \* the old record's login
    bound,      \* chats that have a key: they sent, or resumed or picked one
    chosen,     \* chat -> the key it started on, or its resume or pick named
    ckey,       \* chat -> the team of its last send
    cst,        \* chat -> "run" | "wait_ended"
    wanted, needs, acts, spent, reused,
    known,      \* logins <<fam, gen>> the issuer or the harness made
    famTeam,    \* <<fam, k>>: login family fam was signed in, picked, or saved by the old fx, for key k
    famAcct,    \* login family -> the account it was signed in to, or None
    oldLogins,  \* logins <<k, fam, gen>> the old fx wrote
    pending,    \* sign-ins <<k, fam>> not seen saved yet
    settling,   \* sign-ins <<k, fam>> whose `fx login` ended, until the next read
    sentOld     \* a process sent while the old record held a login

IsEnded(c) ==
    /\ ended[c].on
    /\ \/ creds[c].st = "absent"
       \/ creds[c].fam = ended[c].fam /\ creds[c].gen = ended[c].gen

MCred == [c \in ObsCreds |->
    IF IsEnded(c) THEN [st |-> "ended", fam |-> ended[c].fam, gen |-> ended[c].gen] ELSE creds[c]]
MEntry == [k \in ObsKeys |->
    IF entries[k] # None THEN [cred |-> entries[k], limited |-> FALSE]
    ELSE IF endedKey[k] # None THEN [cred |-> endedKey[k], limited |-> FALSE]
    ELSE EntryNone]
MIndex == idx \cup {k \in ObsKeys : entries[k] = None /\ endedKey[k] # None}
MProcs == {ObsProcOf[c] : c \in ObsProcs}
MWriters == MProcs \cup {"shell", "old"}

M == INSTANCE LoginPerTeam WITH
    Procs <- MProcs, Chats <- ObsProcs, Keys <- ObsKeys,
    ProcOf <- ObsProcOf, StartKey <- [c \in ObsProcs |-> AnyKey],
    Accounts <- ObsAccounts, AcctOf <- ObsAcctOf, OwnIds <- ObsCreds \ ObsAccounts,
    Design <- "B", MaxEnv <- 1000, MaxGen <- 1000, WithLimit <- FALSE, WithLegacy <- TRUE,
    ReplaceWholeStore <- FALSE, KeyLockSharedItem <- FALSE, StaleIndex <- FALSE,
    WatchOneKey <- FALSE, CopyLegacy <- FALSE, KeyedInOldItem <- FALSE,
    UnreadableIsEnded <- FALSE, SwitchAllEveryChat <- FALSE,
    TeamPickCopies <- FALSE, SignInWritesOther <- FALSE, LegacyFallbackAnyKey <- FALSE,
    PickScope <- "chat", RenewScope <- "key", Hold <- FALSE,
    ResumeMovesProcess <- FALSE, RenewMovesOther <- FALSE, PickMovesWindow <- FALSE,
    EndedReachesOther <- FALSE, RenewNoReread <- FALSE,
    store <- [k \in ObsKeys |-> Absent], entry <- MEntry, cred <- MCred,
    famAcct <- famAcct, index <- MIndex, legacy <- legacy,
    lock <- [l \in ObsKeys \cup {"auth"} \cup ObsCreds |-> None],
    wop <- [w \in MWriters |-> [kind |-> "none", k |-> None, by |-> None, c |-> None]],
    snap <- [w \in MWriters |-> [k \in ObsKeys |-> Absent]], snapIndex <- [w \in MWriters |-> MIndex],
    ckey <- ckey, chosen <- chosen, cst <- cst, lines <- [c \in ObsProcs |-> 0],
    pkey <- [q \in MProcs |-> AnyKey], last <- None, held <- [c \in ObsProcs |-> [fam |-> 0, gen |-> 0]],
    endKey <- [c \in ObsProcs |-> None],
    busy <- {}, nextFam <- 0, spent <- spent, wanted <- wanted, needs <- needs,
    acts <- acts, reused <- reused, falseEnded <- FALSE, envUsed <- 0

\* LoginPerTeam's rules on the mapped state.
ModelBroken ==
    (IF M!NoLostLogin THEN {} ELSE {"NoLostLogin"}) \cup
    (IF M!NoSilentMove THEN {} ELSE {"NoSilentMove"}) \cup
    (IF M!NoSpentRefresh THEN {} ELSE {"NoSpentRefresh"}) \cup
    (IF M!NoStuckChat THEN {} ELSE {"NoStuckChat"})

TraceInit ==
    /\ i = 0
    /\ bad = {}
    /\ firstBad = 0
    /\ entries = [k \in ObsKeys |-> None]
    /\ creds = [c \in ObsCreds |-> Absent]
    /\ ended = [c \in ObsCreds |-> NotEnded]
    /\ endedKey = [k \in ObsKeys |-> None]
    /\ idx = {}
    /\ last = ""
    /\ legacy = NoLegacy
    /\ bound = {}
    /\ chosen = [p \in ObsProcs |-> AnyKey]
    /\ ckey = [p \in ObsProcs |-> AnyKey]
    /\ cst = [p \in ObsProcs |-> "run"]
    /\ wanted = {}
    /\ needs = [k \in ObsKeys |-> 0]
    /\ acts = [k \in ObsKeys |-> 0]
    /\ spent = {}
    /\ reused = FALSE
    /\ known = {}
    /\ famTeam = {}
    /\ famAcct = [f \in ObsFams |-> None]
    /\ oldLogins = {}
    /\ pending = {}
    /\ settling = {}
    /\ sentOld = FALSE

Tok(d) == <<d.fam, d.gen>>
EntryIn(set, k) == IF \E e \in set : e.k = k THEN (CHOOSE e \in set : e.k = k).cred ELSE None
CredIn(set, c) ==
    IF \E e \in set : e.c = c
      THEN LET e == CHOOSE e \in set : e.c = c IN [st |-> "live", fam |-> e.fam, gen |-> e.gen]
      ELSE Absent
Same(a, b) == a.st = b.st /\ a.fam = b.fam /\ a.gen = b.gen
\* The login key k's entry names in a read, Absent when none.
KeyLogin(d, k) == IF EntryIn(d.entries, k) = None THEN Absent ELSE CredIn(d.creds, EntryIn(d.entries, k))

\* The old record's login moved into its key's entry and credential.
Moved(d) ==
    /\ legacy.k # None
    /\ d.legacy.k = None
    /\ LET e == KeyLogin(d, legacy.k)
       IN e.st = "live" /\ e.fam = legacy.fam /\ e.gen = legacy.gen

\* A credential's change, as design B's writers make it. An account's
\* credential takes a new family only from a sign-in of that account; one of
\* its own only from a sign-in, a pick, or an old record for each key whose
\* entry names it.
CredStepOk(old, new, c, d) ==
    \/ Same(old, new)
    \/ /\ new.st = "live"
       /\ <<new.fam, new.gen>> \in known
       /\ IF old.st = "live" /\ old.fam = new.fam
            THEN new.gen >= old.gen
            ELSE IF c \in ObsAccounts THEN famAcct[new.fam] = c
            ELSE \A e \in d.entries : e.cred = c => <<new.fam, e.k>> \in famTeam
    \/ /\ new.st = "absent"
       /\ ended[c].on \/ \A e \in d.entries : e.cred # c

\* An entry's change: it keeps its credential, names one that holds its
\* team's login, or goes with a refused login.
EntryStepOk(k, d) ==
    LET new == EntryIn(d.entries, k)
    IN \/ new = entries[k]
       \/ /\ new # None
          /\ LET l == CredIn(d.creds, new) IN l.st = "live" /\ <<l.fam, k>> \in famTeam
       \/ new = None /\ entries[k] # None /\ ended[entries[k]].on

\* What one store read breaks.
StoreBroken(d) ==
    (IF \/ \E c \in ObsCreds : ~CredStepOk(creds[c], CredIn(d.creds, c), c, d)
        \/ \E k \in ObsKeys :
              \/ ~EntryStepOk(k, d)
              \/ (k \in d.index /\ k \notin idx /\ KeyLogin(d, k).st # "live")
              \/ (k \in idx /\ k \notin d.index /\ ~(entries[k] # None /\ ended[entries[k]].on))
       THEN {"StoreStepB"} ELSE {}) \cup
    (IF d.legacy # legacy /\ ~Moved(d) /\ ~(d.legacy.k # None /\ <<d.legacy.k, d.legacy.fam, d.legacy.gen>> \in oldLogins)
       THEN {"OldRecordOnlyOldFx"} ELSE {}) \cup
    (IF d.legacy.k # None /\ sentOld THEN {"MoveOldRecord"} ELSE {}) \cup
    (IF \E s \in settling : ~(KeyLogin(d, s[1]).st = "live" /\ KeyLogin(d, s[1]).fam = s[2] /\ s[1] \in d.index)
       THEN {"SignInSaves"} ELSE {}) \cup
    (IF /\ settling # {}
        /\ \E x \in d.creds : ~ended[x.c].on /\ \A e \in d.entries : e.cred # x.c
       THEN {"NoUnusedCredential"} ELSE {})

\* The login a chat on k reads now: its entry's credential.
OwnLogin(k) == IF MEntry[k].cred = None THEN Absent ELSE MCred[MEntry[k].cred]

Broken(r) ==
    LET d == r.data IN
    CASE r.event = "send" ->
            (IF Tok(d) \notin known THEN {"SendKnownToken"} ELSE {}) \cup
            (IF d.p \notin bound /\ last # d.k THEN {"BindLast"} ELSE {}) \cup
            (IF OwnLogin(d.k).st = "absent" \/ OwnLogin(d.k).fam # d.fam \/ OwnLogin(d.k).gen < d.gen
               THEN {"SendOwnEntry"} ELSE {}) \cup
            (IF d.p \in bound /\ cst[d.p] = "wait_ended" /\ ~M!LiveFor(ckey[d.p]) THEN {"WakeOnOwnKey"} ELSE {})
      [] r.event = "redeem" ->
            IF ~\E c \in ObsCreds : creds[c].st = "live" /\ creds[c].fam = d.fam /\ creds[c].gen = d.gen
              THEN {"RedeemSaved"} ELSE {}
      [] r.event = "wait" ->
            IF M!LiveFor(ckey[d.p]) THEN {"WaitOnOwnKey"} ELSE {}
      [] r.event = "nowait" ->
            IF M!LiveFor(ckey[d.p]) THEN {} ELSE {"WaitsForSignIn"}
      [] r.event = "noanswer" ->
            IF M!LiveFor(ckey[d.p]) THEN {"SignInReachesAll"} ELSE {}
      [] r.event = "signed" ->
            IF d.code # 0 THEN {"SignInSaves"} ELSE {}
      [] r.event = "store" -> StoreBroken(d)
      [] OTHER -> {}

Rest == <<entries, creds, ended, endedKey, idx, last, legacy, bound, chosen, ckey, cst, wanted,
          needs, acts, spent, reused, known, famTeam, famAcct, oldLogins, pending, settling, sentOld>>

Step(r) ==
    LET d == r.data IN
    CASE r.event = "oldsignin" ->
            /\ known' = known \cup {Tok(d)}
            /\ famTeam' = famTeam \cup {<<d.fam, d.k>>}
            /\ oldLogins' = oldLogins \cup {<<d.k, d.fam, d.gen>>}
            /\ sentOld' = FALSE
            /\ UNCHANGED <<entries, creds, ended, endedKey, idx, last, legacy, bound, chosen, ckey,
                           cst, wanted, needs, acts, spent, reused, famAcct, pending, settling>>
      [] r.event = "signin" ->
            \* A person's sign-in answers a chat waiting on k (LoginPerTeam
            \* PersonSignInAction, Answers).
            /\ acts' = IF M!Answers(d.k) THEN [acts EXCEPT ![d.k] = @ + 1] ELSE acts
            /\ known' = known \cup {<<d.fam, 0>>}
            /\ famTeam' = famTeam \cup {<<d.fam, d.k>>}
            /\ famAcct' = [famAcct EXCEPT ![d.fam] = IF d.acct = "none" THEN None ELSE d.acct]
            /\ pending' = pending \cup {<<d.k, d.fam>>}
            /\ UNCHANGED <<entries, creds, ended, endedKey, idx, last, legacy, bound, chosen, ckey,
                           cst, wanted, needs, spent, reused, oldLogins, settling, sentOld>>
      [] r.event = "pick" ->
            \* LoginPerTeam TeamPick: an entry for the picked key names the same
            \* credential, and the chat moves to it by the person's choice.
            /\ chosen' = [chosen EXCEPT ![d.p] = d.k]
            /\ ckey' = [ckey EXCEPT ![d.p] = d.k]
            /\ bound' = bound \cup {d.p}
            /\ famTeam' = famTeam \cup {<<d.fam, d.k>>}
            /\ pending' = pending \cup {<<d.k, d.fam>>}
            /\ UNCHANGED <<entries, creds, ended, endedKey, idx, last, legacy, cst,
                           wanted, needs, acts, spent, reused, known, famAcct, oldLogins, settling,
                           sentOld>>
      [] r.event = "resume" ->
            \* LoginPerTeam Resume: only this chat moves to the saved key.
            /\ chosen' = [chosen EXCEPT ![d.p] = d.k]
            /\ ckey' = [ckey EXCEPT ![d.p] = d.k]
            /\ bound' = bound \cup {d.p}
            /\ UNCHANGED <<entries, creds, ended, endedKey, idx, last, legacy, cst, wanted, needs,
                           acts, spent, reused, known, famTeam, famAcct, oldLogins, pending, settling,
                           sentOld>>
      [] r.event = "signed" ->
            \* Its commit is done (LoginPerTeam CommitKeyed, "signin"); the
            \* next read must show it.
            /\ settling' = IF d.code = 0 THEN settling \cup {s \in pending : s[1] = d.k} ELSE settling
            /\ pending' = {s \in pending : s[1] # d.k}
            /\ UNCHANGED <<entries, creds, ended, endedKey, idx, last, legacy, bound, chosen, ckey,
                           cst, wanted, needs, acts, spent, reused, known, famTeam, famAcct, oldLogins, sentOld>>
      [] r.event = "send" ->
            /\ bound' = bound \cup {d.p}
            /\ chosen' = IF d.p \in bound THEN chosen
                         ELSE [chosen EXCEPT ![d.p] = IF last \in ObsKeys THEN last ELSE d.k]
            /\ ckey' = [ckey EXCEPT ![d.p] = d.k]
            /\ cst' = [cst EXCEPT ![d.p] = "run"]
            /\ sentOld' = (sentOld \/ legacy.k # None)
            /\ UNCHANGED <<entries, creds, ended, endedKey, idx, last, legacy, wanted, needs, acts,
                           spent, reused, known, famTeam, famAcct, oldLogins, pending, settling>>
      [] r.event = "redeem" ->
            /\ reused' = (reused \/ Tok(d) \in spent)
            /\ spent' = spent \cup {Tok(d)}
            /\ UNCHANGED <<entries, creds, ended, endedKey, idx, last, legacy, bound, chosen, ckey,
                           cst, wanted, needs, acts, known, famTeam, famAcct, oldLogins, pending, settling, sentOld>>
      [] r.event = "issue" ->
            /\ known' = known \cup {Tok(d)}
            /\ UNCHANGED <<entries, creds, ended, endedKey, idx, last, legacy, bound, chosen, ckey,
                           cst, wanted, needs, acts, spent, reused, famTeam, famAcct, oldLogins, pending,
                           settling, sentOld>>
      [] r.event = "refuse" ->
            \* LoginPerTeam CommitKeyed, "fail": the credential holding the
            \* login ended, and every team on it needs the person once.
            LET holders == {c \in ObsCreds : creds[c].st = "live" /\ creds[c].fam = d.fam /\ creds[c].gen = d.gen}
                onIt == {k \in ObsKeys : entries[k] \in holders}
            IN /\ ended' = [c \in ObsCreds |-> IF c \in holders THEN [on |-> TRUE, fam |-> d.fam, gen |-> d.gen] ELSE ended[c]]
               /\ endedKey' = [k \in ObsKeys |-> IF k \in onIt THEN entries[k] ELSE endedKey[k]]
               /\ needs' = [k \in ObsKeys |-> IF k \in onIt THEN needs[k] + 1 ELSE needs[k]]
               /\ UNCHANGED <<entries, creds, idx, last, legacy, bound, chosen, ckey, cst, wanted,
                              acts, spent, reused, known, famTeam, famAcct, oldLogins, pending, settling, sentOld>>
      [] r.event = "wait" ->
            /\ cst' = [cst EXCEPT ![d.p] = "wait_ended"]
            /\ UNCHANGED <<entries, creds, ended, endedKey, idx, last, legacy, bound, chosen, ckey,
                           wanted, needs, acts, spent, reused, known, famTeam, famAcct, oldLogins, pending,
                           settling, sentOld>>
      [] r.event \in {"start", "answer", "revoke", "nowait", "noanswer"} ->
            UNCHANGED Rest
      [] r.event = "store" ->
            LET newEntries == [k \in ObsKeys |-> EntryIn(d.entries, k)]
                newCreds == [c \in ObsCreds |-> CredIn(d.creds, c)]
                saved == {s \in pending \cup settling :
                            KeyLogin(d, s[1]).st = "live" /\ KeyLogin(d, s[1]).fam = s[2] /\ s[1] \in d.index}
            IN /\ entries' = newEntries
               /\ creds' = newCreds
               /\ idx' = d.index
               /\ last' = d.last
               /\ legacy' = d.legacy
               \* A login another sign-in replaced is no longer the ended one.
               /\ ended' = [c \in ObsCreds |->
                              IF ended[c].on /\ newCreds[c].st = "live"
                                 /\ (newCreds[c].fam # ended[c].fam \/ newCreds[c].gen # ended[c].gen)
                                THEN NotEnded ELSE ended[c]]
               /\ endedKey' = [k \in ObsKeys |-> IF newEntries[k] # None THEN None ELSE endedKey[k]]
               \* LoginPerTeam CommitKeyed, "signin" and "migrate": the key is wanted.
               /\ wanted' = wanted \cup {s[1] : s \in saved \cup settling}
                               \cup (IF Moved(d) THEN {legacy.k} ELSE {})
               /\ pending' = pending \ saved
               /\ settling' = {}
               /\ UNCHANGED <<bound, chosen, ckey, cst, needs, acts, spent, reused, known, famTeam, famAcct,
                              oldLogins, sentOld>>
      [] OTHER -> FALSE

TraceNext ==
    /\ i < Len(ObsTrace)
    /\ Step(ObsTrace[i + 1])
    /\ LET now == Broken(ObsTrace[i + 1]) \cup ModelBroken
       IN /\ bad' = bad \cup now
          /\ firstBad' = IF firstBad = 0 /\ now # {}
                           THEN IF ModelBroken # {} /\ i > 0 THEN i ELSE i + 1
                           ELSE firstBad
    /\ i' = i + 1

\* Sentinels for the driver: TLC reports NotDone violated exactly when the
\* whole trace matches, NotDoneClean when it matches keeping every rule, also
\* LoginPerTeam's on the last state, and NotDoneDirty when it matches
\* breaking one.
AllBroken == bad \cup ModelBroken
NotDone == i < Len(ObsTrace)
NotDoneClean == i < Len(ObsTrace) \/ AllBroken # {}
NotDoneDirty == i < Len(ObsTrace) \/ AllBroken = {}
====
