---- MODULE LoginPerTeam ----
\* fx logins kept side by side, one per login key (Vercel account and team;
\* later ChatGPT, Grok, Google account), shared by several fx processes on one
\* profile, each with several chats (FXC-3064). Design "B" is the landed store
\* for the Vercel login (src/core/auth/login_store.zig, oauth_session.zig):
\* one entry per key (~/.fx/logins/<key>.json: the team, the account, and the
\* id of its credential, no secret) and an index of keys (~/.fx/logins.json),
\* both changed under ~/.fx/logins.lock; and the tokens kept once per Vercel
\* account, in a credential (~/.fx/credentials/<id>.json, or Keychain service
\* FX_OAUTH_LOGIN_V2.<id>) under that credential's own lock
\* (~/.fx/credentials/<id>.lock). A login whose account fx does not know (a
\* moved old record, or a sign-in whose answer names no account) has a
\* credential of its own. A team pick on a working login adds an entry that
\* points at the same credential and copies no token; a sign-in of an account
\* writes that account's credential, so it reaches every team of the account;
\* a renewal writes only the credential. A new fx moves the old one-login
\* record (auth.json, FX_OAUTH_SESSION_V1) into one entry and a credential of
\* its own under auth.lock, reads it back, and only then deletes the old
\* record: a stated exception to RULES.md R3.5, the same as the file-to-
\* Keychain move, since two live copies of one rotating login redeem one
\* refresh token twice (NoSpentRefresh, planted bug CopyLegacy). When the
\* store cannot open, or the move failed, a new fx reads the old record in
\* place, but only for a chat whose own key the record is (LegacyServe;
\* planted bug LegacyFallbackAnyKey: a team-A chat replays with team B's
\* old record).
\* In "B" each chat has its own login key (ckey), also among the chats of one
\* fx process: a chat sends, renews, refuses and limits only on its key's
\* login. Planned in fx: until the key per chat and the resume binding land,
\* fx keeps one login key per process, which every chat of a window shares,
\* and a resume leaves the chat on that key. A resume of a session saved on key k moves only that chat to k
\* (Resume; planted bug ResumeMovesProcess: every chat of the process moves).
\* A sign-in or a team pick in a chat moves that chat (PickScope "chat") or
\* every chat of its window (PickScope "window", the person's choice for the
\* window), and sets the index's last key; a new chat starts on the key of
\* the chat it was opened from, or on the last key when its process has no
\* other chat (NewChat). A renewal is shared by the chats of one process on
\* one key (RenewScope "key"), or each chat renews its own copy of the
\* tokens, re-read under the credential lock (RenewScope "chat"; planted bug
\* RenewNoReread). A refused renewal ends only its key (EndedOnlyOwnKey;
\* planted bug EndedReachesOther), and a renewal's login reaches only its
\* key's chats (planted bug RenewMovesOther: the shared app.auth selection).
\* fx plans PickScope "chat" and RenewScope "key" (design-b-chat); "window"
\* and per-chat renewals are the designs it was compared with.
\* Hold is fx at 2d74228a: one process key (pkey) for all chats of a window;
\* a resume in a window with other chats leaves the resumed chat on its own
\* key, and a chat whose key is not the process key is refused at admission
\* (Admitted) even while its login works (NoHeldChat).
\* Design "current" is fx before that store; design "A" is the rejected
\* alternative, kept as it was compared. Still design, not landed: the
\* "ended" fact (a refused renewal still removes the key's entry), renewal
\* before expiry, and usage limits with switches (WithLimit).
\* SharedLoginRefresh.tla models one key's rotation after a 401; this model
\* takes that as one atomic renewal and checks what the keys add.
\*
\* Each chat is bound to one key. A key's login has a state: live, ended
\* (renewal refused), limited (the team's usage limit), or absent. Writers (fx
\* processes, `fx login` in a shell, and an old fx that knows only the
\* one-login record) change the store under a lock, in two steps: Begin reads
\* it under the lock, Commit writes. Chats read their own key without a lock
\* (in "B" its entry, then its credential), as fx reads the login today
\* (oauth_session.zig loadKeychainProfile), and a per-process watch wakes
\* waiting chats about once a second (request_recovery.zig waitForSend).
\*
\* Design selects the store:
\*   "current"  fx before the keyed store: one record, one team
\*              (oauth_session.zig Session); a sign-in replaces it, a
\*              process's chats share one team (app.auth), a wait shows two
\*              lines and refuses another team (app_callbacks.zig
\*              CredentialAuthorityChanged)
\*   "A"        not built: one Keychain item or file holding every entry; each
\*              write reads, changes one entry, and writes the whole item
\*              under auth.lock
\*   "B"        the landed store: entries and the index under the index lock,
\*              written in one step at Commit; credentials under a lock each,
\*              taken at Begin. A limit is a team's fact, kept in its entry
\* In "A" and "B" the keyed store has new names. The old one-login record
\* stays the old fx's: a new fx moves a login it finds there into the keyed
\* store and deletes the record, both under auth.lock, which old fx takes too.
\* In "B" a key stands for a login key, `<account>.<team>`; a moved old record
\* keeps its key here (in fx, its team without an account part).
\*
\* Rules:
\*   NoStuckChat        a waiting chat waits on a cause the store shows for its
\*                      own key, its process watches that key, and the person
\*                      acts at most once per key per cause
\*   NoSilentMove       a chat's key changes only by the person's choice
\*   NoHeldChat         a chat whose key holds a working login is not refused
\*                      a send
\*   EndedOnlyOwnKey    a chat shows "login ended" only for its own key
\*   OneLinePerProblem  a chat shows one line for one problem
\*   NoLostLogin        a sign-in for one key never removes another key's
\*                      login, and in "B" a key of account X holds only X's
\*                      tokens or a login of no known account: a sign-in of
\*                      account Y never changes X's credential or entries
\*   NoSpentRefresh     no refresh token is redeemed twice (two copies of one
\*                      login, as an old record and a keyed entry, or two
\*                      teams of one account, would be)
\*   NoFalseEnded       a store read that fails (a Keychain timeout) never marks
\*                      a login ended
\*   SignInReachesAll   a chat that waits on a key whose login is live again
\*                      goes on (liveness)
\*   LimitEnds          a chat that waits on a limit goes on at the reset or
\*                      by the person's switch (liveness)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,          \* new fx processes
    Chats,          \* chats; each lives in one process
    Keys,           \* login keys
    ProcOf,         \* chat -> process
    StartKey,       \* chat -> the key it starts on
    Accounts,       \* B: Vercel accounts; at most two start with a login
    AcctOf,         \* B: key -> its account, or "none" when fx knows none
    OwnIds,         \* B: ids of credentials of their own (no known account)
    Design,         \* "current", "A", or "B"
    MaxEnv,         \* environment and person events, at most
    MaxGen,         \* renewals per login, at most
    WithLimit,      \* model usage limits and switches
    WithLegacy,     \* model an old fx on the same profile
    PickScope,      \* B: "chat" or "window": the chats a sign-in or team pick in a chat moves
    RenewScope,     \* B: "key" (one renewal per key per process) or "chat" (a copy per chat)
    Hold,           \* B: fx at 2d74228a: one process key, a resumed chat held off it
    \* planted bugs
    ReplaceWholeStore,  \* A: a sign-in writes only its own entry as the item
    KeyLockSharedItem,  \* A: a lock per key around the one shared item
    StaleIndex,         \* B: the index is written from a copy read at Begin
    WatchOneKey,        \* a process watches only its first chat's key
    CopyLegacy,         \* migration copies the old record and keeps it
    KeyedInOldItem,     \* the keyed store reuses the old record's name
    UnreadableIsEnded,  \* a failed store read marks the login ended
    SwitchAllEveryChat, \* switch-all moves every chat on the key
    TeamPickCopies,     \* B: a team pick copies the token into a credential of its own
    SignInWritesOther,  \* B: a sign-in of account Y writes account X's credential
    LegacyFallbackAnyKey, \* B: the old record read in place serves a chat on any key
    ResumeMovesProcess, \* B: a resume moves every chat of its process
    RenewMovesOther,    \* B: a renewal's login goes to every chat of the process
    PickMovesWindow,    \* B, PickScope "chat": a pick moves the other chats of the window
    EndedReachesOther,  \* B: a refusal of key k ends the process's chats on other keys
    RenewNoReread       \* B, RenewScope "chat": a renewal redeems the chat's copy without a re-read

None == "none"
Shell == "shell"
Old == "old"
Writers == Procs \cup {Shell} \cup (IF WithLegacy THEN {Old} ELSE {})
Fams == 0..(MaxEnv + 1)
Gens == 0..MaxGen
States == {"absent", "live", "ended", "limited"}
Absent == [st |-> "absent", fam |-> 0, gen |-> 0]
NoRecord == [k |-> None, fam |-> 0, gen |-> 0]
NoOp == [kind |-> "none", k |-> None, by |-> None, c |-> None]
EntryNone == [cred |-> None, limited |-> FALSE]
CredIds == Accounts \cup OwnIds
AllItem == "all"
\* The keyed store itself, as an item whose read fails: busy while the store
\* cannot open ("B", with an old fx on the profile).
StoreItem == "store"
\* Keychain items: the credentials in "B", the one item otherwise.
Items == IF Design = "B" THEN CredIds \cup (IF WithLegacy THEN {StoreItem} ELSE {}) ELSE {AllItem}
\* A lock per key only in A's planted bug; one lock otherwise ("B" locks
\* credentials, see OpLocks).
KeyLocked == Design = "A" /\ KeyLockSharedItem
LockOf(k) == IF KeyLocked THEN k ELSE "auth"
Locks == Keys \cup {"auth"} \cup CredIds
ChatsOf(p) == {c \in Chats : ProcOf[c] = p}
\* The account of the first chat's key; a second account starts on family 1.
FirstAcct == AcctOf[StartKey[CHOOSE c \in Chats : TRUE]]
InitFam(a) == IF a = FirstAcct THEN 0 ELSE 1

VARIABLES
    store,      \* current, A: key -> entry [st, fam, gen]
    entry,      \* B: key -> [cred, limited]: its credential, or None, and its team's limit
    cred,       \* B: credential -> [st, fam, gen], st in absent, live, ended
    famAcct,    \* B: login family -> the account it was signed in to, or None (ghost)
    index,      \* A, B: the keys the index lists
    legacy,     \* the old one-login record [k, fam, gen], k = None when none
    lock,       \* lock -> writer holding it, or None
    wop,        \* writer -> its op in flight, or None
    snap,       \* writer -> the store it read at Begin
    snapIndex,  \* writer -> the index it read at Begin
    ckey,       \* chat -> its key
    chosen,     \* chat -> the key the person chose for it (ghost)
    cst,        \* chat -> "run" | "wait_ended" | "wait_limit"
    lines,      \* chat -> lines it shows for its problem
    pkey,       \* Hold: process -> the login key all its chats use (the shared app.auth)
    last,       \* B: the index's last key, or None
    held,       \* B, RenewScope "chat": chat -> its copy of the tokens [fam, gen]
    endKey,     \* chat -> the key whose "login ended" line it shows, or None (ghost)
    busy,       \* items whose next read fails (Keychain timeout; StoreItem: the store cannot open)
    nextFam,    \* the next login family a sign-in creates
    spent,      \* redeemed refresh tokens
    wanted,     \* keys the person signed in to and did not sign out (ghost)
    needs,      \* key -> causes that need the person: ended, signed out
    acts,       \* key -> the person's sign-ins in answer to a waiting chat
    reused,     \* a refresh token was redeemed twice (ghost)
    falseEnded, \* a failed read marked a login ended (ghost)
    envUsed

vars == <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex, ckey,
          chosen, cst, lines, pkey, last, held, endKey, busy, nextFam, spent, wanted, needs, acts, reused,
          falseEnded, envUsed>>

\* What a chat on key k reads: in "B" its entry, then its credential.
View(k) ==
    IF Design # "B" THEN store[k]
    ELSE IF entry[k].cred = None THEN Absent
    ELSE LET c == cred[entry[k].cred]
         IN IF c.st = "live" /\ entry[k].limited THEN [c EXCEPT !.st = "limited"] ELSE c
CredOf(k) == IF Design = "B" THEN entry[k].cred ELSE None
Visible(k) ==
    /\ View(k).st # "absent"
    /\ (Design = "B" => k \in index)
LiveFor(k) == Visible(k) /\ View(k).st = "live"
\* The wait a chat shows for its key's fact in the store.
WaitFor(k) == IF Visible(k) /\ View(k).st = "limited" THEN "wait_limit" ELSE "wait_ended"
Watched(p) ==
    IF WatchOneKey
      THEN {ckey[CHOOSE c \in ChatsOf(p) : TRUE]}
      ELSE {ckey[c] : c \in ChatsOf(p)}
Waiting(c) == cst[c] # "run"
EnvOk == envUsed < MaxEnv
\* Hold: a chat whose key is not its process key is refused at admission: it
\* shows a notice and sends nothing.
Admitted(c) == ~Hold \/ ckey[c] = pkey[ProcOf[c]]
\* "B": a sign-in or a team pick in chat c moves to key k the chats the
\* person chose: c, or with PickScope "window" every chat of c's window. With
\* Hold, c and every chat of the window on the process key (not held off it)
\* move, and the process key with them. With the planted bug PickMovesWindow
\* the window's chats move although only c was chosen. A chat that moves to
\* another key starts again there: its line for the old key goes.
PickMove(c, k) ==
    LET p == ProcOf[c]
        picked(d) == IF Hold THEN ProcOf[d] = p /\ (d = c \/ ckey[d] = pkey[p])
                     ELSE IF PickScope = "window" THEN ProcOf[d] = p
                     ELSE d = c
        moves(d) == picked(d) \/ (PickMovesWindow /\ ProcOf[d] = p)
        fresh(d) == moves(d) /\ ckey[d] # k
    IN /\ ckey' = [d \in Chats |-> IF moves(d) THEN k ELSE ckey[d]]
       /\ chosen' = [d \in Chats |-> IF picked(d) THEN k ELSE chosen[d]]
       /\ cst' = [d \in Chats |-> IF fresh(d) THEN "run" ELSE cst[d]]
       /\ lines' = [d \in Chats |-> IF fresh(d) THEN 0 ELSE lines[d]]
       /\ endKey' = [d \in Chats |-> IF fresh(d) THEN None ELSE endKey[d]]
       /\ pkey' = IF Hold THEN [pkey EXCEPT ![p] = k] ELSE pkey
\* The line a chat shows when it waits on its key: "login ended" names the key.
EndLine(c) == IF WaitFor(ckey[c]) = "wait_ended" THEN ckey[c] ELSE None
\* The Keychain item a chat on k reads.
ItemOf(k) == IF Design = "B" THEN entry[k].cred ELSE AllItem
\* B: credential ids of their own that no entry or op in flight uses.
OwnFree == {o \in OwnIds : (\A k \in Keys : entry[k].cred # o) /\ (\A w \in Writers : wop[w].c # o)}

Ops ==
    [kind : {"signin", "renew", "fail", "logout", "migrate", "limit", "oldsignin", "oldrefresh"},
     k : Keys \cup {None}, by : Chats \cup {Shell, None}, c : CredIds \cup {None}]

TypeOK ==
    /\ store \in [Keys -> [st : States, fam : Fams, gen : Gens]]
    /\ entry \in [Keys -> [cred : CredIds \cup {None}, limited : BOOLEAN]]
    /\ cred \in [CredIds -> [st : {"absent", "live", "ended"}, fam : Fams, gen : Gens]]
    /\ index \subseteq Keys
    /\ lock \in [Locks -> Writers \cup {None}]
    /\ ckey \in [Chats -> Keys]
    /\ cst \in [Chats -> {"run", "wait_ended", "wait_limit"}]
    /\ lines \in [Chats -> 0..2]
    /\ pkey \in [Procs -> Keys]
    /\ last \in Keys \cup {None}
    /\ held \in [Chats -> [fam : Fams, gen : Gens]]
    /\ endKey \in [Chats -> Keys \cup {None}]
    /\ busy \subseteq Items

StartKeys == {k \in Keys : \E c \in Chats : StartKey[c] = k}

InitStore == [k \in Keys |->
    IF k \in StartKeys
      THEN [st |-> "live", fam |-> 0, gen |-> 0]
      ELSE Absent]

InitEntry == [k \in Keys |->
    IF Design = "B" /\ k \in StartKeys THEN [cred |-> AcctOf[k], limited |-> FALSE] ELSE EntryNone]

InitCred == [c \in CredIds |->
    IF c \in Accounts /\ \E k \in Keys : InitEntry[k].cred = c
      THEN [st |-> "live", fam |-> InitFam(c), gen |-> 0]
      ELSE Absent]

Init ==
    /\ store = IF Design = "current"
                 THEN [k \in Keys |-> IF k = StartKey[CHOOSE c \in Chats : TRUE] THEN InitStore[k] ELSE Absent]
                 ELSE IF Design = "B" THEN [k \in Keys |-> Absent]
                 ELSE InitStore
    /\ entry = InitEntry
    /\ cred = InitCred
    /\ famAcct = [f \in Fams |->
                   IF \E a \in Accounts : InitCred[a].st = "live" /\ InitFam(a) = f
                     THEN CHOOSE a \in Accounts : InitCred[a].st = "live" /\ InitFam(a) = f
                     ELSE None]
    /\ index = {k \in Keys : InitStore[k].st # "absent"}
    /\ legacy = NoRecord
    /\ lock = [l \in Locks |-> None]
    /\ wop = [w \in Writers |-> NoOp]
    /\ snap = [w \in Writers |-> InitStore]
    /\ snapIndex = [w \in Writers |-> {}]
    /\ ckey = StartKey
    /\ chosen = StartKey
    /\ cst = [c \in Chats |-> "run"]
    /\ lines = [c \in Chats |-> 0]
    /\ pkey = [p \in Procs |-> StartKey[CHOOSE c \in ChatsOf(p) : TRUE]]
    /\ last = IF Design = "B" THEN StartKey[CHOOSE c \in Chats : TRUE] ELSE None
    /\ held = [c \in Chats |->
                 IF Design = "B" /\ InitEntry[StartKey[c]].cred \in CredIds
                   THEN [fam |-> InitCred[InitEntry[StartKey[c]].cred].fam, gen |-> 0]
                   ELSE [fam |-> 0, gen |-> 0]]
    /\ endKey = [c \in Chats |-> None]
    /\ busy = {}
    /\ nextFam = 2
    /\ spent = {}
    /\ wanted = {k \in Keys : InitStore[k].st # "absent"}
    /\ needs = [k \in Keys |-> 0]
    /\ acts = [k \in Keys |-> 0]
    /\ reused = FALSE
    /\ falseEnded = FALSE
    /\ envUsed = 0

\* ---------------------------------------------------------------- writers

\* The locks an op takes at Begin. The old record's lock is auth.lock, which
\* the old fx and a migration take; in "current" and "A" it is also the
\* store's lock. In "B" an op takes its credential's lock; entries and the
\* index change in one step at Commit, under the index lock.
OpLocks(op) ==
    CASE op.kind \in {"oldsignin", "oldrefresh"} -> {"auth"}
      [] op.kind = "migrate" -> IF Design = "B" THEN {"auth", op.c} ELSE {"auth", LockOf(legacy.k)}
      [] Design = "B" -> IF op.kind = "limit" THEN {} ELSE {op.c}
      [] OTHER -> {LockOf(op.k)}

\* The credential a sign-in for k writes in "B": its account's, or one of its
\* own when fx knows no account.
SignInCreds(k) ==
    IF Design # "B" THEN {None}
    ELSE IF SignInWritesOther /\ Accounts \ {AcctOf[k]} # {}
      THEN {CHOOSE a \in Accounts \ {AcctOf[k]} : TRUE}
    ELSE IF AcctOf[k] # None THEN {AcctOf[k]}
    ELSE OwnFree

\* A person's sign-in answers a chat waiting on its key while the store does
\* not hold a live login for it.
\* While a sign-in for the key is in flight, its line says so, and the person
\* does not start a second one.
Answers(k) ==
    /\ \E c \in Chats : ckey[c] = k /\ cst[c] = "wait_ended"
    /\ WaitFor(k) = "wait_ended"
    /\ ~LiveFor(k)
    /\ ~\E w \in Writers : wop[w].kind # "none" /\ wop[w].kind = "signin" /\ wop[w].k = k

\* Writer w takes op's locks and reads the store.
Take(w, op) ==
    /\ wop[w].kind = "none"
    /\ \A l \in OpLocks(op) : lock[l] = None
    /\ lock' = [l \in Locks |-> IF l \in OpLocks(op) THEN w ELSE lock[l]]
    /\ wop' = [wop EXCEPT ![w] = op]
    /\ snap' = [snap EXCEPT ![w] = store]
    /\ snapIndex' = [snapIndex EXCEPT ![w] = index]

Begin(w, op) ==
    /\ Take(w, op)
    /\ acts' = IF op.kind = "signin" /\ Answers(op.k)
                 THEN [acts EXCEPT ![op.k] = @ + 1] ELSE acts
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, ckey, chosen, cst, lines, busy,
                   nextFam, spent, wanted, needs, reused, falseEnded, envUsed, pkey, last, held, endKey>>

\* An environment or person event: Begin, counted.
BeginEnv(w, op) ==
    /\ EnvOk
    /\ Take(w, op)
    /\ envUsed' = envUsed + 1
    /\ acts' = IF op.kind = "signin" /\ Answers(op.k)
                 THEN [acts EXCEPT ![op.k] = @ + 1] ELSE acts
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, ckey, chosen, cst, lines, busy,
                   nextFam, spent, wanted, needs, reused, falseEnded, pkey, last, held, endKey>>

\* Person: sign in for key k, in a chat or in a shell.
PersonSignInAction(k, by) ==
    LET w == IF by = Shell THEN Shell ELSE ProcOf[by]
    IN \E c \in SignInCreds(k) : BeginEnv(w, [kind |-> "signin", k |-> k, by |-> by, c |-> c])

\* Background renewal by a process that has a chat on a live key: one for
\* the key's chats in that process.
StartRenew(p, k) ==
    /\ Design # "B" \/ RenewScope = "key"
    /\ View(k).st = "live"
    /\ View(k).gen < MaxGen
    /\ \E c \in ChatsOf(p) : ckey[c] = k /\ Admitted(c)
    /\ Begin(p, [kind |-> "renew", k |-> k, by |-> None, c |-> CredOf(k)])

\* RenewScope "chat": chat c renews its own copy of its key's tokens.
StartRenewChat(c) ==
    /\ Design = "B"
    /\ RenewScope = "chat"
    /\ Admitted(c)
    /\ View(ckey[c]).st = "live"
    /\ View(ckey[c]).gen < MaxGen
    /\ Begin(ProcOf[c], [kind |-> "renew", k |-> ckey[c], by |-> c, c |-> CredOf(ckey[c])])

\* The issuer refuses a renewal (an environment event).
StartRefusedRenewAction(p, k) ==
    /\ View(k).st = "live"
    /\ \E c \in ChatsOf(p) : ckey[c] = k /\ Admitted(c)
    /\ BeginEnv(p, [kind |-> "fail", k |-> k, by |-> None, c |-> CredOf(k)])

\* Person: `fx logout` or `/logout` removes one key's login.
PersonLogout(w, k) ==
    /\ w \in Procs \cup {Shell}
    /\ Visible(k)
    /\ BeginEnv(w, [kind |-> "logout", k |-> k, by |-> None, c |-> CredOf(k)])

\* A team reaches its limit: the process that saw it records it.
StartLimit(p, k) ==
    /\ WithLimit
    /\ LiveFor(k)
    /\ \E c \in ChatsOf(p) : ckey[c] = k /\ Admitted(c)
    /\ BeginEnv(p, [kind |-> "limit", k |-> k, by |-> None, c |-> None])

\* A new fx finds a login in the old record and moves it, in "B" into a
\* credential of its own.
StartMigrate(p) ==
    /\ WithLegacy
    /\ Design # "current"
    /\ ~KeyedInOldItem
    /\ legacy.k # None
    /\ \E c \in (IF Design = "B" THEN OwnFree ELSE {None}) :
         Begin(p, [kind |-> "migrate", k |-> legacy.k, by |-> None, c |-> c])

\* The old fx signs in, or renews the login in its record.
StartOld(kind, k) ==
    /\ WithLegacy
    /\ Design # "current"
    /\ kind = "oldrefresh" => legacy.k # None
    /\ BeginEnv(Old, [kind |-> kind, k |-> k, by |-> None, c |-> None])

\* The store after writing `entry` for key k, from what writer w read ("A",
\* "current").
WriteEntry(w, k, e) ==
    IF Design = "current" \/ ReplaceWholeStore
      THEN [j \in Keys |-> IF j = k THEN e ELSE Absent]
      ELSE [snap[w] EXCEPT ![k] = e]
IndexWith(w, k) == (IF StaleIndex THEN snapIndex[w] ELSE index) \cup {k}
IndexWithout(w, k) == (IF StaleIndex THEN snapIndex[w] ELSE index) \ {k}

\* Redeem a refresh token: a spent one is a reuse. In "B" a family is one
\* login wherever it is kept, so the token is its family and generation.
Redeem(k, fam, gen) ==
    LET t == IF Design = "B" THEN <<None, fam, gen>> ELSE <<k, fam, gen>>
    IN [spent |-> spent \cup {t}, reuse |-> t \in spent]

Release(w) == [l \in Locks |-> IF lock[l] = w THEN None ELSE lock[l]]

\* "current" and "A": one store of entries.
CommitStore(w) ==
    LET op == wop[w]
        k == op.k
    IN CASE op.kind = "signin" ->
              LET e == [st |-> "live", fam |-> nextFam, gen |-> 0]
              IN /\ store' = WriteEntry(w, k, e)
                 /\ index' = IndexWith(w, k)
                 /\ nextFam' = nextFam + 1
                 /\ wanted' = wanted \cup {k}
                 \* Today a sign-in in a chat sets the team of every chat in
                 \* that process (app.auth).
                 /\ ckey' = IF Design = "current" /\ op.by \in Chats
                              THEN [c \in Chats |-> IF ProcOf[c] = ProcOf[op.by] THEN k ELSE ckey[c]]
                              ELSE ckey
                 /\ chosen' = IF Design = "current" /\ op.by \in Chats
                                THEN [chosen EXCEPT ![op.by] = k] ELSE chosen
                 /\ UNCHANGED <<legacy, spent, needs, reused>>
         [] op.kind = "renew" ->
              LET e == store[k]
                  r == Redeem(k, e.fam, e.gen)
              IN /\ IF e.st = "live"
                      THEN /\ store' = WriteEntry(w, k, [e EXCEPT !.gen = @ + 1])
                           /\ spent' = r.spent
                           /\ reused' = (reused \/ r.reuse)
                      ELSE UNCHANGED <<store, spent, reused>>
                 /\ UNCHANGED <<index, legacy, nextFam, wanted, ckey, chosen, needs>>
         [] op.kind = "fail" ->
              /\ IF store[k].st = "live"
                   THEN /\ store' = WriteEntry(w, k, [store[k] EXCEPT !.st = "ended"])
                        /\ needs' = [needs EXCEPT ![k] = @ + 1]
                   ELSE UNCHANGED <<store, needs>>
              /\ UNCHANGED <<index, legacy, nextFam, wanted, ckey, chosen, spent, reused>>
         [] op.kind = "logout" ->
              /\ store' = WriteEntry(w, k, Absent)
              /\ index' = IndexWithout(w, k)
              /\ wanted' = wanted \ {k}
              /\ needs' = [needs EXCEPT ![k] = @ + 1]
              /\ UNCHANGED <<legacy, nextFam, ckey, chosen, spent, reused>>
         [] op.kind = "limit" ->
              /\ IF store[k].st = "live"
                   THEN store' = WriteEntry(w, k, [store[k] EXCEPT !.st = "limited"])
                   ELSE UNCHANGED store
              /\ UNCHANGED <<index, legacy, nextFam, wanted, ckey, chosen, needs, spent, reused>>
         [] op.kind = "migrate" ->
              /\ IF legacy.k = k /\ k # None
                   THEN /\ store' = WriteEntry(w, k, [st |-> "live", fam |-> legacy.fam, gen |-> legacy.gen])
                        /\ index' = IndexWith(w, k)
                        /\ wanted' = wanted \cup {k}
                        /\ legacy' = IF CopyLegacy THEN legacy ELSE NoRecord
                   ELSE UNCHANGED <<store, index, wanted, legacy>>
              /\ UNCHANGED <<nextFam, ckey, chosen, needs, spent, reused>>
         [] op.kind = "oldsignin" ->
              /\ legacy' = [k |-> k, fam |-> nextFam, gen |-> 0]
              /\ nextFam' = nextFam + 1
              \* The planted bug: the keyed store kept the old record's name,
              \* so the old fx writes one login over all of them.
              /\ store' = IF KeyedInOldItem
                            THEN [j \in Keys |-> IF j = k THEN [st |-> "live", fam |-> nextFam, gen |-> 0] ELSE Absent]
                            ELSE store
              /\ index' = IF KeyedInOldItem THEN {k} ELSE index
              /\ UNCHANGED <<wanted, ckey, chosen, needs, spent, reused>>
         [] op.kind = "oldrefresh" ->
              /\ IF legacy.k # None /\ legacy.gen < MaxGen
                   THEN LET r == Redeem(legacy.k, legacy.fam, legacy.gen)
                        IN /\ legacy' = [legacy EXCEPT !.gen = @ + 1]
                           /\ spent' = r.spent
                           /\ reused' = (reused \/ r.reuse)
                   ELSE UNCHANGED <<legacy, spent, reused>>
              /\ UNCHANGED <<store, index, nextFam, wanted, ckey, chosen, needs>>

\* "B": the credential under its lock, then entries and the index in one
\* step under the index lock.
CommitKeyed(w) ==
    LET op == wop[w]
        k == op.k
        c == op.c
    IN CASE op.kind = "signin" ->
              \* A sign-in of an account writes the account's credential, so
              \* it reaches every team entry of that account.
              /\ cred' = [cred EXCEPT ![c] = [st |-> "live", fam |-> nextFam, gen |-> 0]]
              /\ entry' = [entry EXCEPT ![k] = [cred |-> c, limited |-> FALSE]]
              /\ index' = IndexWith(w, k)
              /\ famAcct' = [famAcct EXCEPT ![nextFam] = AcctOf[k]]
              /\ nextFam' = nextFam + 1
              /\ wanted' = wanted \cup {k}
              /\ last' = k
              \* A sign-in in a chat moves the chats the person chose to the key.
              /\ IF op.by \in Chats THEN PickMove(op.by, k) ELSE UNCHANGED <<ckey, chosen, pkey, cst, lines, endKey>>
              /\ UNCHANGED <<legacy, spent, needs, reused, held>>
         [] op.kind = "renew" ->
              \* A renewal writes only the credential. With RenewScope "chat"
              \* the chat re-reads the credential under its lock: when it
              \* holds a newer token than the chat's copy, the chat adopts it
              \* and redeems nothing.
              LET e == cred[c]
                  d == op.by
                  own == d \in Chats
                  h == IF own THEN held[d] ELSE [fam |-> e.fam, gen |-> e.gen]
                  redeem == ~own \/ RenewNoReread \/ (h.fam = e.fam /\ h.gen = e.gen)
                  r == Redeem(k, h.fam, h.gen)
                  new == [fam |-> h.fam, gen |-> h.gen + 1]
              IN /\ IF e.st = "live" /\ e.gen < MaxGen /\ h.gen < MaxGen
                      THEN IF redeem
                             THEN /\ cred' = [cred EXCEPT ![c] = [st |-> "live", fam |-> new.fam, gen |-> new.gen]]
                                  /\ spent' = r.spent
                                  /\ reused' = (reused \/ r.reuse)
                                  /\ held' = IF own THEN [held EXCEPT ![d] = new] ELSE held
                             ELSE /\ held' = [held EXCEPT ![d] = [fam |-> e.fam, gen |-> e.gen]]
                                  /\ UNCHANGED <<cred, spent, reused>>
                      ELSE UNCHANGED <<cred, spent, reused, held>>
                 \* The planted bug: the renewed login becomes the process's
                 \* selection, so every chat of the process now sends on k.
                 /\ ckey' = IF RenewMovesOther
                              THEN [x \in Chats |-> IF ProcOf[x] = w THEN k ELSE ckey[x]]
                              ELSE ckey
                 /\ UNCHANGED <<entry, index, famAcct, legacy, nextFam, wanted, chosen, needs, pkey, last,
                                endKey, cst, lines>>
         [] op.kind = "fail" ->
              \* The credential's login ended: every team on it needs the person.
              \* Its chats see it at their next send (Stop). The planted bug
              \* EndedReachesOther: the process shows "login ended" for k in
              \* its chats on other keys too.
              /\ IF cred[c].st = "live"
                   THEN LET other(x) == EndedReachesOther /\ ProcOf[x] = w /\ ckey[x] # k
                        IN /\ cred' = [cred EXCEPT ![c].st = "ended"]
                           /\ needs' = [j \in Keys |-> IF entry[j].cred = c THEN needs[j] + 1 ELSE needs[j]]
                           /\ cst' = [x \in Chats |-> IF other(x) THEN "wait_ended" ELSE cst[x]]
                           /\ lines' = [x \in Chats |-> IF other(x) THEN 1 ELSE lines[x]]
                           /\ endKey' = [x \in Chats |-> IF other(x) THEN k ELSE endKey[x]]
                   ELSE UNCHANGED <<cred, needs, cst, lines, endKey>>
              /\ UNCHANGED <<entry, index, famAcct, legacy, nextFam, wanted, ckey, chosen, spent, reused, pkey, last, held>>
         [] op.kind = "logout" ->
              \* Only this key's entry and index line go, and the credential
              \* once no listed entry uses it.
              /\ entry' = [entry EXCEPT ![k] = EntryNone]
              /\ index' = IndexWithout(w, k)
              /\ cred' = IF \E j \in index' : j # k /\ entry[j].cred = c
                           THEN cred ELSE [cred EXCEPT ![c] = Absent]
              /\ wanted' = wanted \ {k}
              /\ needs' = [needs EXCEPT ![k] = @ + 1]
              /\ last' = IF last = k THEN None ELSE last
              /\ UNCHANGED <<famAcct, legacy, nextFam, ckey, chosen, spent, reused, pkey, held, endKey, cst, lines>>
         [] op.kind = "limit" ->
              /\ entry' = IF View(k).st = "live" THEN [entry EXCEPT ![k].limited = TRUE] ELSE entry
              /\ UNCHANGED <<cred, index, famAcct, legacy, nextFam, wanted, ckey, chosen, needs, spent, reused, pkey, last, held, endKey,
                             cst, lines>>
         [] op.kind = "migrate" ->
              /\ IF legacy.k = k /\ k # None
                   THEN /\ cred' = [cred EXCEPT ![c] = [st |-> "live", fam |-> legacy.fam, gen |-> legacy.gen]]
                        /\ entry' = [entry EXCEPT ![k] = [cred |-> c, limited |-> FALSE]]
                        /\ index' = IndexWith(w, k)
                        /\ wanted' = wanted \cup {k}
                        /\ legacy' = IF CopyLegacy THEN legacy ELSE NoRecord
                   ELSE UNCHANGED <<cred, entry, index, wanted, legacy>>
              /\ UNCHANGED <<famAcct, nextFam, ckey, chosen, needs, spent, reused, pkey, last, held, endKey,
                             cst, lines>>
         [] op.kind = "oldsignin" ->
              /\ legacy' = [k |-> k, fam |-> nextFam, gen |-> 0]
              /\ nextFam' = nextFam + 1
              /\ UNCHANGED <<cred, entry, index, famAcct, wanted, ckey, chosen, needs, spent, reused, pkey, last, held, endKey,
                             cst, lines>>
         [] op.kind = "oldrefresh" ->
              /\ IF legacy.k # None /\ legacy.gen < MaxGen
                   THEN LET r == Redeem(legacy.k, legacy.fam, legacy.gen)
                        IN /\ legacy' = [legacy EXCEPT !.gen = @ + 1]
                           /\ spent' = r.spent
                           /\ reused' = (reused \/ r.reuse)
                   ELSE UNCHANGED <<legacy, spent, reused>>
              /\ UNCHANGED <<cred, entry, index, famAcct, nextFam, wanted, ckey, chosen, needs, pkey, last, held, endKey,
                             cst, lines>>

Commit(w) ==
    /\ wop[w].kind # "none"
    /\ IF Design = "B"
         THEN CommitKeyed(w) /\ UNCHANGED store
         ELSE CommitStore(w) /\ UNCHANGED <<entry, cred, famAcct, pkey, last, held, endKey, cst, lines>>
    /\ lock' = Release(w)
    /\ wop' = [wop EXCEPT ![w] = NoOp]
    /\ UNCHANGED <<snap, snapIndex, busy, acts, falseEnded, envUsed>>

\* ------------------------------------------------------------------ chats

\* A chat's request finds its login not live: it waits, with one line, or
\* today with two (the error and the wait).
Stop(c) ==
    /\ cst[c] = "run"
    /\ Admitted(c)
    /\ ~LiveFor(ckey[c])
    /\ ItemOf(ckey[c]) \notin busy
    /\ cst' = [cst EXCEPT ![c] = WaitFor(ckey[c])]
    /\ lines' = [lines EXCEPT ![c] = IF Design = "current" THEN 2 ELSE 1]
    /\ endKey' = [endKey EXCEPT ![c] = EndLine(c)]
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex, ckey,
                   chosen, busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, envUsed, pkey, last, held>>

\* A process's watch reads the keys its waiting chats wait on. It wakes each
\* chat whose login is live, and moves a chat's line to its key's current
\* fact, such as from "ended" to "limit" when the login came back and the
\* team then reached its limit. A read that fails changes nothing.
Watch(p) ==
    /\ \E c \in ChatsOf(p) : Waiting(c) /\ ckey[c] \in Watched(p)
    /\ LET seen(c) == Waiting(c) /\ ckey[c] \in Watched(p) /\ ItemOf(ckey[c]) \notin busy
           wake(c) == seen(c) /\ LiveFor(ckey[c])
           shift(c) == seen(c) /\ ~LiveFor(ckey[c]) /\ cst[c] # WaitFor(ckey[c])
           miss(c) == Waiting(c) /\ ckey[c] \in Watched(p) /\ ItemOf(ckey[c]) \in busy
           falseEnd(c) == UnreadableIsEnded /\ miss(c) /\ View(ckey[c]).st = "live"
       IN /\ \E c \in ChatsOf(p) : wake(c) \/ shift(c) \/ falseEnd(c)
          /\ cst' = [c \in Chats |-> IF c \in ChatsOf(p) /\ wake(c) THEN "run"
                                     ELSE IF c \in ChatsOf(p) /\ shift(c) THEN WaitFor(ckey[c])
                                     ELSE cst[c]]
          /\ lines' = [c \in Chats |-> IF c \in ChatsOf(p) /\ wake(c) THEN 0 ELSE lines[c]]
          /\ endKey' = [c \in Chats |-> IF c \in ChatsOf(p) /\ wake(c) THEN None
                                        ELSE IF c \in ChatsOf(p) /\ shift(c) THEN EndLine(c)
                                        ELSE endKey[c]]
          /\ IF \E c \in ChatsOf(p) : falseEnd(c)
               THEN LET c0 == CHOOSE c \in ChatsOf(p) : falseEnd(c)
                    IN /\ IF Design = "B"
                            THEN /\ cred' = [cred EXCEPT ![entry[ckey[c0]].cred].st = "ended"]
                                 /\ UNCHANGED store
                            ELSE /\ store' = [store EXCEPT ![ckey[c0]].st = "ended"]
                                 /\ UNCHANGED cred
                       /\ falseEnded' = TRUE
               ELSE UNCHANGED <<store, cred, falseEnded>>
    /\ UNCHANGED <<entry, famAcct, index, legacy, lock, wop, snap, snapIndex, ckey, chosen, busy,
                   nextFam, spent, wanted, needs, acts, reused, envUsed, pkey, last, held>>

\* The limit's reset time comes.
Reset(k) ==
    /\ WithLimit
    /\ View(k).st = "limited"
    /\ IF Design = "B"
         THEN /\ entry' = [entry EXCEPT ![k].limited = FALSE]
              /\ UNCHANGED store
         ELSE /\ store' = [store EXCEPT ![k].st = "live"]
              /\ UNCHANGED entry
    /\ UNCHANGED <<cred, famAcct, index, legacy, lock, wop, snap, snapIndex, ckey, chosen, cst,
                   lines, busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, envUsed, pkey, last, held, endKey>>

\* Person: switch this chat (s) to another key.
SwitchOne(c, k) ==
    /\ WithLimit
    /\ EnvOk
    /\ cst[c] = "wait_limit"
    /\ k # ckey[c]
    /\ ckey' = [ckey EXCEPT ![c] = k]
    /\ chosen' = [chosen EXCEPT ![c] = k]
    /\ cst' = [cst EXCEPT ![c] = "run"]
    /\ lines' = [lines EXCEPT ![c] = 0]
    /\ endKey' = [endKey EXCEPT ![c] = None]
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex, busy,
                   nextFam, spent, wanted, needs, acts, reused, falseEnded, pkey, last, held>>

\* Person: switch every chat that waits on this limit (a), in every process.
SwitchAll(from, k) ==
    /\ WithLimit
    /\ EnvOk
    /\ from # k
    /\ \E c \in Chats : ckey[c] = from /\ cst[c] = "wait_limit"
    /\ LET waits(c) == ckey[c] = from /\ cst[c] = "wait_limit"
           moves(c) == IF SwitchAllEveryChat THEN ckey[c] = from ELSE waits(c)
       IN /\ ckey' = [c \in Chats |-> IF moves(c) THEN k ELSE ckey[c]]
          /\ chosen' = [c \in Chats |-> IF waits(c) THEN k ELSE chosen[c]]
          /\ cst' = [c \in Chats |-> IF moves(c) THEN "run" ELSE cst[c]]
          /\ lines' = [c \in Chats |-> IF moves(c) THEN 0 ELSE lines[c]]
          /\ endKey' = [c \in Chats |-> IF moves(c) THEN None ELSE endKey[c]]
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex, busy,
                   nextFam, spent, wanted, needs, acts, reused, falseEnded, pkey, last, held>>

\* Person: pick another team for a chat that is not waiting (/setup).
Setup(c, k) ==
    /\ EnvOk
    /\ cst[c] = "run"
    /\ k # ckey[c]
    /\ IF Design = "B"
         THEN PickMove(c, k) /\ last' = k
         ELSE /\ ckey' = IF Design = "current"
                          THEN [d \in Chats |-> IF ProcOf[d] = ProcOf[c] THEN k ELSE ckey[d]]
                          ELSE [ckey EXCEPT ![c] = k]
              /\ chosen' = [chosen EXCEPT ![c] = k]
              /\ UNCHANGED <<pkey, last, endKey, cst, lines>>
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex,
                   busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, held>>

\* Person, "B": pick another team of the same account on a working login
\* (`fx teams`, the picker after a sign-in). The new entry points at the
\* same credential, in one step under the index lock, and the chat moves to
\* it; no token is copied.
TeamPick(c, k) ==
    /\ Design = "B"
    /\ EnvOk
    /\ cst[c] = "run"
    /\ k # ckey[c]
    /\ AcctOf[k] = AcctOf[ckey[c]]
    /\ Admitted(c)
    /\ LiveFor(ckey[c])
    /\ LET src == entry[ckey[c]].cred
       IN IF TeamPickCopies
            THEN \E o \in OwnFree :
                   /\ cred' = [cred EXCEPT ![o] = cred[src]]
                   /\ entry' = [entry EXCEPT ![k] = [cred |-> o, limited |-> FALSE]]
            ELSE /\ entry' = [entry EXCEPT ![k] = [cred |-> src, limited |-> FALSE]]
                 /\ UNCHANGED cred
    /\ index' = index \cup {k}
    /\ PickMove(c, k)
    /\ last' = k
    /\ wanted' = wanted \cup {k}
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<store, famAcct, legacy, lock, wop, snap, snapIndex, busy, nextFam,
                   spent, needs, acts, reused, falseEnded, held>>

\* Person, "B": resume in chat c a session saved on key k (the picker, or
\* /resume): only c moves to k. With the planted bug every chat of its
\* process moves to k, as when the resume rebinds the process's shared
\* app.auth. With Hold (fx at 2d74228a) the process key moves only when c is
\* the only chat of its process; otherwise c stays on k, off the process key,
\* and is refused (Admitted).
Resume(c, k) ==
    /\ Design = "B"
    /\ EnvOk
    /\ cst[c] = "run"
    /\ k # ckey[c]
    /\ LET p == ProcOf[c]
       IN /\ ckey' = IF ResumeMovesProcess
                       THEN [d \in Chats |-> IF ProcOf[d] = p THEN k ELSE ckey[d]]
                       ELSE [ckey EXCEPT ![c] = k]
          /\ pkey' = IF Hold /\ ChatsOf(p) = {c} THEN [pkey EXCEPT ![p] = k] ELSE pkey
    /\ chosen' = [chosen EXCEPT ![c] = k]
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex, cst,
                   lines, busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, last, held,
                   endKey>>

\* Person, "B": open chat c anew from chat d of its window: it starts on d's
\* key. A chat whose process has no other chat (a new window) starts on the
\* index's last key.
NewChat(c) ==
    /\ Design = "B"
    /\ ~Hold
    /\ EnvOk
    /\ LET others == ChatsOf(ProcOf[c]) \ {c}
       IN \E k \in Keys :
            /\ IF others # {} THEN \E d \in others : k = ckey[d] ELSE k = last
            /\ ckey[c] # k \/ cst[c] # "run"
            /\ ckey' = [ckey EXCEPT ![c] = k]
            /\ chosen' = [chosen EXCEPT ![c] = k]
    /\ cst' = [cst EXCEPT ![c] = "run"]
    /\ lines' = [lines EXCEPT ![c] = 0]
    /\ endKey' = [endKey EXCEPT ![c] = None]
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex, busy,
                   nextFam, spent, wanted, needs, acts, reused, falseEnded, pkey, last, held>>

\* "B": the store cannot open, or the old record's move failed, so a new fx
\* reads the old record in place. It serves chat c only when the record's key
\* is c's own key (team, and account where known): c goes on with the
\* record's login. With the planted bug it serves a chat on any key, which
\* then sends under the record's key (NoSilentMove).
LegacyServe(c) ==
    /\ Design = "B"
    /\ StoreItem \in busy
    /\ legacy.k # None
    /\ LegacyFallbackAnyKey \/ legacy.k = ckey[c]
    /\ Admitted(c)
    /\ ckey[c] # legacy.k \/ cst[c] # "run"
    /\ ckey' = [ckey EXCEPT ![c] = legacy.k]
    /\ cst' = [cst EXCEPT ![c] = "run"]
    /\ lines' = [lines EXCEPT ![c] = 0]
    /\ endKey' = [endKey EXCEPT ![c] = None]
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex, chosen,
                   busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, envUsed, pkey, last, held>>

\* The Keychain times out one read of an item, and later answers again. In
\* "B" only a credential some entry uses is read, and the store itself can
\* fail to open.
KeychainBusy(i) ==
    /\ EnvOk
    /\ i \notin busy
    /\ Design = "B" => (i = StoreItem \/ \E k \in Keys : entry[k].cred = i)
    /\ busy' = busy \cup {i}
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex, ckey,
                   chosen, cst, lines, nextFam, spent, wanted, needs, acts, reused, falseEnded, pkey, last, held, endKey>>

KeychainBack(i) ==
    /\ i \in busy
    /\ busy' = busy \ {i}
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, lock, wop, snap, snapIndex, ckey,
                   chosen, cst, lines, nextFam, spent, wanted, needs, acts, reused, falseEnded,
                   envUsed, pkey, last, held, endKey>>

Next ==
    \/ \E k \in Keys, by \in Chats \cup {Shell} : PersonSignInAction(k, by)
    \/ \E p \in Procs, k \in Keys : StartRenew(p, k) \/ StartRefusedRenewAction(p, k) \/ StartLimit(p, k)
    \/ \E w \in Procs \cup {Shell}, k \in Keys : PersonLogout(w, k)
    \/ \E p \in Procs : StartMigrate(p) \/ Watch(p)
    \/ \E k \in Keys : StartOld("oldsignin", k) \/ Reset(k)
    \/ StartOld("oldrefresh", None)
    \/ \E w \in Writers : Commit(w)
    \/ \E c \in Chats : Stop(c) \/ LegacyServe(c) \/ StartRenewChat(c) \/ NewChat(c)
    \/ \E c \in Chats, k \in Keys : SwitchOne(c, k) \/ Setup(c, k) \/ TeamPick(c, k) \/ Resume(c, k)
    \/ \E k \in Keys : \E from \in Keys : SwitchAll(from, k)
    \/ \E i \in Items : KeychainBusy(i) \/ KeychainBack(i)
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A w \in Writers : WF_vars(Commit(w))
    /\ \A p \in Procs : WF_vars(Watch(p))
    /\ \A k \in Keys : WF_vars(Reset(k))
    /\ \A i \in Items : WF_vars(KeychainBack(i))

\* ------------------------------------------------------------------ rules

\* A person's sign-in follows only a line that says the login ended while the
\* store says so too; a stale line moves within one watch, which is why its
\* chat's process must watch the key.
NoStuckChat ==
    /\ \A k \in Keys : acts[k] <= needs[k]
    /\ \A c \in Chats : (Waiting(c) /\ (LiveFor(ckey[c]) \/ cst[c] # WaitFor(ckey[c])))
                          => ckey[c] \in Watched(ProcOf[c])

NoSilentMove == \A c \in Chats : ckey[c] = chosen[c]

\* A chat whose key holds a working login is let send.
NoHeldChat == \A c \in Chats : LiveFor(ckey[c]) => Admitted(c)

\* A "login ended" line names the chat's own key.
EndedOnlyOwnKey == \A c \in Chats : cst[c] = "wait_ended" => endKey[c] = ckey[c]

OneLinePerProblem == \A c \in Chats : lines[c] <= 1

\* In "B" a key of a known account holds its own account's tokens, or a
\* login of no known account (a moved old record).
OwnLogin(k) ==
    \/ Design # "B"
    \/ AcctOf[k] = None
    \/ famAcct[View(k).fam] \in {AcctOf[k], None}

NoLostLogin == \A k \in wanted : Visible(k) /\ OwnLogin(k)

NoSpentRefresh == ~reused

NoFalseEnded == ~falseEnded

\* While the login stays live, the chat goes on; a sign-out before the next
\* watch keeps it waiting, as it must.
SignInReachesAll == \A c \in Chats : (cst[c] = "wait_ended" /\ LiveFor(ckey[c])) ~> (cst[c] = "run" \/ ~LiveFor(ckey[c]))

\* At the reset (Reset is fair: time passes) or by a switch, unless the login
\* ended or was signed out meanwhile, which shows the ended line instead.
LimitEnds == \A c \in Chats : (cst[c] = "wait_limit") ~> (cst[c] # "wait_limit" \/ ~Visible(ckey[c]))

====
