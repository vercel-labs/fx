---- MODULE LoginPerTeam ----
\* fx logins kept side by side, one per login key (Vercel account and team;
\* later ChatGPT, Grok, Google account), shared by several fx processes on one
\* profile, each with several chats. Design "B" is the landed store
\* for the Vercel login (src/core/auth/login_store.zig, oauth_session.zig):
\* one entry per key (~/.fx/logins/<key>.json: the team, the account, and the
\* id of its credential, no secret) and an index of keys (~/.fx/logins.json),
\* both changed under ~/.fx/logins.lock; and the tokens kept once per Vercel
\* account, in a credential (~/.fx/credentials/<id>.json, or Keychain service
\* FX_OAUTH_LOGIN_V2.<id>) under that credential's own lock
\* (~/.fx/credentials/<id>.lock). A login whose account fx does not know (a
\* sign-in whose answer names no account) has a
\* credential of its own. A team pick on a working login adds an entry that
\* points at the same credential and copies no token; a sign-in of an account
\* writes that account's credential, so it reaches every team of the account;
\* a renewal writes only the credential. A new fx never moves the old
\* one-login record (auth.json, FX_OAUTH_SESSION_V1): an old fx that still
\* runs reads only that record, so a move signs it out, and its next sign-in
\* writes a record the next move takes again (OldLoginKept, planted bug
\* MoveLegacy). A copy instead redeems one refresh token twice
\* (NoSpentRefresh, planted bug CopyLegacy). A new fx reads the old record in
\* place while the store has no login of the record's key or cannot open,
\* but only for a chat whose own key the record is (LegacyServe; planted bug
\* LegacyFallbackAnyKey: a team-A chat replays with team B's old record),
\* and renews it in place under auth.lock, which old fx takes too
\* (StartLegacyRenew). A team pick in a chat on the old record neither
\* rewrites it nor copies its tokens: it files entries for the chat's key and
\* the picked key that name the old record itself (the reserved credential
\* "L"), so the other chats on the record's key go on, and a renewal of any
\* key on "L" renews the one record under auth.lock (TeamPick; planted bug
\* PickRewritesLegacy: the pick rewrites the record's team, and the record's
\* key loses its login, NoLostLogin). Only a person's sign-out of a key on
\* "L" removes the record (OldLoginKept).
\* With WithAccountCheck the old fx also signs in again, to any account and
\* team, and switches the record's team; each of its writes, a renewal too,
\* drops the account a new fx checked for the record (its fx_account, here
\* legacy.chk). A chat on the record, in place or by an entry on "L", sends
\* only after checkOldLogin (oauth_session.zig) lets it (Send): the account it
\* expects is its process's (ProcessKey.old_account, oldAcct), else its
\* entry's (old_record_account, entryAcct). The record's checked account the
\* same as the expected one: it sends under its own team, also when the
\* record names another (oldTeam, OldLoginTeam); none: the check asks the
\* issuer under auth.lock (credentials.zig checkOldLoginAccount: userinfo,
\* which spends no refresh token, after a renewal of an expired token; a
\* refusal renews once in place and asks again, AccountStep) and writes the
\* found account into the record; another account, a second refusal, or no
\* account named: the chat is paused, and the record keeps old fx's login
\* (OldLoginKept). A chat with no account to expect uses a record of its own
\* team as it is and is paused when the record moves to another team; fx
\* learns the account only when its own process renews the record
\* (RenewLearns, learnOldLoginAccount), never on a read. A sign-in in its
\* process forgets the process's account and resumes its paused chats. A chat that sent with one account never sends with
\* another's without a sign-in in its process, nor under a team it did not
\* choose (NoSilentAccountSwitch, NoSilentMove; planted bugs SkipAccountCheck,
\* TrustMissingAccount, SendRecordTeam), and a check that finds another
\* account never drops the record (planted bug MismatchDropsRecord). A team
\* pick on the record checks or learns the account first, and its entries
\* keep it, so a chat on them checks against it (TeamPick; planted bug
\* PickSkipsLearn); a chat on an entry whose account differs from its
\* process's pauses (AccountsDiffer; planted bug ProcessAccountFirst). A
\* turn's model pick that finds the record's token changed takes it only
\* when the issuer names it the same account as the turn's own token; it
\* keeps the turn's token only when the turn's account is the process's
\* old-login account, against which a later 401 renewal (TurnRenew) is
\* checked, and otherwise stops the turn; with no account to compare, the
\* process takes the turn token's account (TurnPick; planted bugs
\* TrustProcessCheck, LearnFromRecordToken, AdoptOnNoAnswer,
\* MarkRecordFromTurn, KeepUnboundTurnToken, KeepWhenProcessDiffers). With
\* StartOnOld, new fx starts on the old record in place: the first chat's
\* key has no store login, only the record's.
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
\* stays the old fx's. In "A", the compared design, a new fx moves a login
\* it finds there into the keyed store and deletes the record, both under
\* auth.lock, which old fx takes too; in "B" it reads and renews the record
\* in place. In "B" a key stands for a login key, `<account>.<team>`; the old
\* record keeps its key here (in fx, its team without an account part).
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
\*   OldLoginKept       in "B" a new fx removes the old fx's login from the
\*                      old record only by a person's sign-out
\*   NoSilentAccountSwitch  a chat that sent with the old record's login of
\*                      one account never sends with another account's
\*                      unless the person signed in in its process since,
\*                      and the record's checked account is its tokens' own
\*   NoFalseEnded       a store read that fails (a Keychain timeout) never marks
\*                      a login ended
\*   SignInReachesAll   a chat that waits on a key whose login is live again
\*                      goes on (liveness); in "B", an SSO sign-in (F-010)
\*                      writes an isolated grant reaching only the target team,
\*                      while a plain sign-in reaches sibling teams sharing the
\*                      account's credential
\*   NoStalePin         in "B", no KeyMutation finishes AcquireCredLock +
\*                      VerifyPinned holding a lock on a credential that
\*                      entry[op.k] no longer points to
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
    WithAccountCheck, \* B: old fx signs in to any account and switches teams; chats check the account
    StartOnOld,     \* B: the first chat's key starts on the old record in place
    \* planted bugs
    ReplaceWholeStore,  \* A: a sign-in writes only its own entry as the item
    KeyLockSharedItem,  \* A: a lock per key around the one shared item
    StaleIndex,         \* B: the index is written from a copy read at Begin
    WatchOneKey,        \* a process watches only its first chat's key
    CopyLegacy,         \* migration copies the old record and keeps it
    MoveLegacy,         \* B: a new fx moves the old record into the store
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
    RenewNoReread,      \* B, RenewScope "chat": a renewal redeems the chat's copy without a re-read
    PickRewritesLegacy, \* B: a team pick on the old record rewrites the record's key
    SkipAccountCheck,   \* B: a chat sends with whatever the old record holds
    TrustMissingAccount, \* B: a record with no checked account counts as the expected one
    MismatchDropsRecord, \* B: a check that finds another account drops the old record
    SendRecordTeam,     \* B: a chat sends under the record's team when the account is the same
    PickSkipsLearn,     \* B: a team pick files entries without learning the account it could
    ProcessAccountFirst, \* B: the process's account outranks a differing entry account
    LearnFromRecordToken, \* B: a turn's pick learns the account of the record's token, not the turn's
    AdoptOnNoAnswer,    \* B: a turn's pick takes the new token when userinfo does not name both accounts
    TrustProcessCheck,  \* B: a turn's pick trusts a read matched with the process's account
    KeepUnboundTurnToken, \* B: a turn's pick keeps the turn's token when its account is unknown
    KeepWhenProcessDiffers, \* B: a turn's pick keeps the turn's token when the process's account is another
    MarkRecordFromTurn  \* B: a turn's pick saves the turn token's account as the record's fx_account

\* B: split `Take` into PeekEntry -> AcquireCredLock -> VerifyPinned (and allow
\* isolated per-team SSO grants from `OwnFree` in `SignInCreds`). Defined FALSE
\* here so existing PR configs keep atomic `Take` and finish within the CI
\* budget; `LoginPerTeam-design-b-stale-pin.cfg` and
\* `LoginPerTeam-mutant-b-stale-pin.cfg` override it via `<- SplitTakeOn`.
SplitTake == FALSE
SplitTakeOn == TRUE

\* B: planted bug: skip re-verifying entry[op.k].cred = op.c after acquiring
\* cred.lock (KeyMutation.beginWithBudgetOptions). Defined FALSE here so
\* existing LoginPerTeam-*.cfg files remain valid without declaring it;
\* LoginPerTeam-mutant-b-stale-pin.cfg overrides it via `<- SkipVerifyPinnedOn`.
SkipVerifyPinned == FALSE
SkipVerifyPinnedOn == TRUE

None == "none"
Shell == "shell"
Old == "old"
Writers == Procs \cup {Shell} \cup (IF WithLegacy THEN {Old} ELSE {})
Fams == 0..(MaxEnv + 2)
Gens == 0..MaxGen
States == {"absent", "live", "ended", "limited"}
Absent == [st |-> "absent", fam |-> 0, gen |-> 0]
\* ended: the issuer refused the record's renewal (a new fx's, on a key on "L").
\* chk: the account a new fx checked for the record's tokens (fx_account).
NoRecord == [k |-> None, fam |-> 0, gen |-> 0, ended |-> FALSE, chk |-> None]
NoOp == [kind |-> "none", k |-> None, by |-> None, c |-> None]
EntryNone == [cred |-> None, limited |-> FALSE]
CredIds == Accounts \cup OwnIds
\* B: the reserved credential an entry names to point at the old record
\* itself; its lock is the old record's, auth.lock.
LegacyCred == "L"
CredLock(c) == IF c = LegacyCred THEN "auth" ELSE c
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
\* StartOnOld: the key the old record starts on, as family 2 of its account.
OldStartKey == StartKey[CHOOSE c \in Chats : TRUE]
OldStartFam == 2

VARIABLES
    store,      \* current, A: key -> entry [st, fam, gen]
    entry,      \* B: key -> [cred, limited]: its credential, or None, and its team's limit
    cred,       \* B: credential -> [st, fam, gen], st in absent, live, ended
    famAcct,    \* B: login family -> the account it was signed in to, or None (ghost)
    index,      \* A, B: the keys the index lists
    legacy,     \* the old one-login record [k, fam, gen], k = None when none
    lock,       \* lock -> writer holding it, or None
    wop,        \* writer -> its op in flight, or None
    wphase,     \* writer -> "idle" | "peeked" | "locked" | "pinned" (B pin protocol)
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
    stalePin,   \* B: a writer bypassed VerifyPinned after entry[op.k].cred moved (ghost)
    envUsed,
    oldAcct,    \* B: process -> the account it checked for the old record's login, or None
    oldTeam,    \* B: process -> the key it took the old record in place under, or None
    entryAcct,  \* B: key -> its entry's old_record_account, while the entry names "L"
    pickAcct,   \* key -> the account the team pick that filed its "L" entry knew or could learn (ghost)
    paused,     \* B: chats that wait for the person to confirm their account
    sentAcct,   \* chat -> the account of the old record's login it last sent with (ghost)
    acctSwitch, \* a chat sent with another account's login, no sign-in between (ghost)
    teamSwitch, \* a chat sent under a team it did not choose (ghost)
    keptSend,   \* a chat sent under its own team while the record named another (ghost)
    turn,       \* B: chat -> the token family its turn sends [on, fam], on FALSE before its first send
    boundAcct   \* chat -> the account of the token a model pick kept for its turn, or None (ghost)

checkVars == <<oldAcct, oldTeam, entryAcct, pickAcct, paused, sentAcct, acctSwitch, teamSwitch, keptSend,
               turn, boundAcct>>

vars == <<store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, ckey,
          chosen, cst, lines, pkey, last, held, endKey, busy, nextFam, spent, wanted, needs, acts, reused,
          falseEnded, stalePin, envUsed, checkVars>>

\* B: the old record as a credential: its tokens, while it holds a login.
OldRecordCred ==
    IF legacy.k = None THEN Absent
    ELSE [st |-> IF legacy.ended THEN "ended" ELSE "live", fam |-> legacy.fam, gen |-> legacy.gen]
CredRec(c) == IF c = LegacyCred THEN OldRecordCred ELSE cred[c]
\* What a chat on key k reads: in "B" its entry, then its credential, or the
\* old record's tokens when the entry names "L".
View(k) ==
    IF Design # "B" THEN store[k]
    ELSE IF entry[k].cred = None THEN Absent
    ELSE LET c == CredRec(entry[k].cred)
         IN IF c.st = "live" /\ entry[k].limited THEN [c EXCEPT !.st = "limited"] ELSE c
CredOf(k) == IF Design = "B" THEN entry[k].cred ELSE None
\* B: k currently points to an isolated per-team grant (SSO, F-010, or moved
\* legacy credential) rather than its shared account credential.
IsIsolatedGrant(k) == Design = "B" /\ entry[k].cred \in OwnIds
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
    [kind : {"signin", "renew", "fail", "logout", "migrate", "limit", "oldsignin", "oldrefresh", "oldteam"},
     k : Keys \cup {None}, by : Chats \cup {Shell, None}, c : CredIds \cup {None, LegacyCred}]

TypeOK ==
    /\ store \in [Keys -> [st : States, fam : Fams, gen : Gens]]
    /\ entry \in [Keys -> [cred : CredIds \cup {None, LegacyCred}, limited : BOOLEAN]]
    /\ legacy \in [k : Keys \cup {None}, fam : Fams, gen : Gens, ended : BOOLEAN, chk : Accounts \cup {None}]
    /\ oldAcct \in [Procs -> Accounts \cup {None}]
    /\ oldTeam \in [Procs -> Keys \cup {None}]
    /\ entryAcct \in [Keys -> Accounts \cup {None}]
    /\ pickAcct \in [Keys -> Accounts \cup {None}]
    /\ paused \subseteq Chats
    /\ sentAcct \in [Chats -> Accounts \cup {None}]
    /\ acctSwitch \in BOOLEAN /\ teamSwitch \in BOOLEAN /\ keptSend \in BOOLEAN
    /\ turn \in [Chats -> [on : BOOLEAN, fam : Fams]]
    /\ boundAcct \in [Chats -> Accounts \cup {None}]
    /\ cred \in [CredIds -> [st : {"absent", "live", "ended"}, fam : Fams, gen : Gens]]
    /\ index \subseteq Keys
    /\ lock \in [Locks -> Writers \cup {None}]
    /\ wphase \in [Writers -> {"idle", "peeked", "locked", "pinned"}]
    /\ stalePin \in BOOLEAN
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

\* The keys the store starts with a login of; with StartOnOld the first
\* chat's key has only the old record's.
StoreStartKeys == IF StartOnOld THEN StartKeys \ {OldStartKey} ELSE StartKeys

InitEntry == [k \in Keys |->
    IF Design = "B" /\ k \in StoreStartKeys THEN [cred |-> AcctOf[k], limited |-> FALSE] ELSE EntryNone]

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
                   ELSE IF StartOnOld /\ f = OldStartFam THEN AcctOf[OldStartKey]
                   ELSE None]
    /\ index = {k \in Keys : InitStore[k].st # "absent"} \cap (IF Design = "B" THEN StoreStartKeys ELSE Keys)
    /\ legacy = IF StartOnOld
                  THEN [k |-> OldStartKey, fam |-> OldStartFam, gen |-> 0, ended |-> FALSE, chk |-> None]
                  ELSE NoRecord
    /\ lock = [l \in Locks |-> None]
    /\ wop = [w \in Writers |-> NoOp]
    /\ wphase = [w \in Writers |-> "idle"]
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
    /\ nextFam = IF StartOnOld THEN OldStartFam + 1 ELSE 2
    /\ spent = {}
    /\ wanted = {k \in Keys : InitStore[k].st # "absent"} \cap (IF Design = "B" THEN StoreStartKeys ELSE Keys)
    \* StartOnOld: the record's key has no store login, one cause that may
    \* need the person, as after the store's sign-out of that key.
    /\ needs = [k \in Keys |-> IF StartOnOld /\ k = OldStartKey THEN 1 ELSE 0]
    /\ acts = [k \in Keys |-> 0]
    /\ reused = FALSE
    /\ falseEnded = FALSE
    /\ stalePin = FALSE
    /\ envUsed = 0
    /\ oldAcct = [p \in Procs |-> None]
    /\ oldTeam = [p \in Procs |-> None]
    /\ entryAcct = [k \in Keys |-> None]
    /\ pickAcct = [k \in Keys |-> None]
    /\ paused = {}
    /\ sentAcct = [c \in Chats |-> None]
    /\ acctSwitch = FALSE
    /\ teamSwitch = FALSE
    /\ keptSend = FALSE
    /\ turn = [c \in Chats |-> [on |-> FALSE, fam |-> 0]]
    /\ boundAcct = [c \in Chats |-> None]

\* ---------------------------------------------------------------- writers

\* The locks an op takes at Begin. The old record's lock is auth.lock, which
\* the old fx and a migration take; in "current" and "A" it is also the
\* store's lock. In "B" an op takes its credential's lock; entries and the
\* index change in one step at Commit, under the index lock.
\* Scalar arguments keep any constant RecordValue out of TLC's shared
\* Action.con, avoiding TLC v1.7.4's unsynchronized RecordValue.normalize()
\* data race across workers.
OpLocks(kind, k, c) ==
    CASE kind \in {"oldsignin", "oldrefresh", "oldteam"} -> {"auth"}
      [] kind = "migrate" -> IF Design = "B" THEN {"auth", c} ELSE {"auth", LockOf(legacy.k)}
      [] Design = "B" -> IF kind = "limit" THEN {} ELSE {CredLock(c)}
      [] OTHER -> {LockOf(k)}

\* The credential a sign-in for k writes in "B": its account's (plain sign-in,
\* reaching sibling teams sharing that account), one isolated per-team grant
\* from OwnFree (grant-scoped SSO, F-010, reaching only k; CHOOSE avoids
\* redundant symmetry across interchangeable free ids), or one of its own when
\* fx knows no account.
SignInCreds(k) ==
    IF Design # "B" THEN {None}
    ELSE IF SignInWritesOther /\ Accounts \ {AcctOf[k]} # {}
      THEN {CHOOSE a \in Accounts \ {AcctOf[k]} : TRUE}
    ELSE IF AcctOf[k] # None
      THEN {AcctOf[k]} \cup (IF SplitTake /\ OwnFree # {} THEN {CHOOSE o \in OwnFree : TRUE} ELSE {})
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

\* B: operations that open a KeyMutation on an existing entry's credential
\* follow PeekEntry -> AcquireCredLock -> VerifyPinned (oauth_session.zig
\* KeyMutation.beginWithBudgetOptions) so lock order stays cred/auth.lock -> logins.lock.
UsesPin(kind, k, c) ==
    /\ SplitTake
    /\ Design = "B"
    /\ kind \in {"renew", "fail", "logout"}
    /\ k \in Keys
    /\ c # None
    /\ entry[k].cred = c

\* Step 1 of KeyMutation.begin: peek entry[k].cred under a brief logins.lock
\* and release logins.lock before taking cred.lock.
PeekEntry(w, kind, k, by, c) ==
    /\ wop[w].kind = "none"
    /\ wphase[w] = "idle"
    /\ UsesPin(kind, k, c)
    /\ UNCHANGED lock
    /\ wop' = [wop EXCEPT ![w] = [kind |-> kind, k |-> k, by |-> by, c |-> c]]
    /\ wphase' = [wphase EXCEPT ![w] = "peeked"]
    /\ snap' = [snap EXCEPT ![w] = store]
    /\ snapIndex' = [snapIndex EXCEPT ![w] = index]

\* Step 2 of KeyMutation.begin: acquire the credential lock (or auth.lock for
\* "L") for the credential peeked in PeekEntry.
AcquireCredLock(w) ==
    LET op == wop[w]
    IN /\ wphase[w] = "peeked"
       /\ \A l \in OpLocks(op.kind, op.k, op.c) : lock[l] = None
       /\ lock' = [l \in Locks |-> IF l \in OpLocks(op.kind, op.k, op.c) THEN w ELSE lock[l]]
       /\ wphase' = [wphase EXCEPT ![w] = "locked"]
       /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, wop, snap, snapIndex, ckey,
                      chosen, cst, lines, pkey, last, held, endKey, busy, nextFam, spent, wanted,
                      needs, acts, reused, falseEnded, stalePin, envUsed, checkVars>>

Release(w) == [l \in Locks |-> IF lock[l] = w THEN None ELSE lock[l]]

\* Step 3 of KeyMutation.begin: re-verify under a brief logins.lock that
\* entry[op.k] still points to op.c while holding cred.lock. If the entry moved
\* or vanished, release the lock and abort (returning to idle). Planted bug
\* SkipVerifyPinned skips the re-check and proceeds on the stale pin.
VerifyPinned(w) ==
    LET op == wop[w]
        stillPinned == entry[op.k].cred = op.c
    IN /\ wphase[w] = "locked"
       /\ IF stillPinned \/ SkipVerifyPinned
            THEN /\ wphase' = [wphase EXCEPT ![w] = "pinned"]
                 /\ stalePin' = (stalePin \/ ~stillPinned)
                 /\ UNCHANGED <<lock, wop>>
            ELSE /\ lock' = Release(w)
                 /\ wop' = [wop EXCEPT ![w] = NoOp]
                 /\ wphase' = [wphase EXCEPT ![w] = "idle"]
                 /\ UNCHANGED stalePin
       /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, snap, snapIndex, ckey,
                      chosen, cst, lines, pkey, last, held, endKey, busy, nextFam, spent, wanted,
                      needs, acts, reused, falseEnded, envUsed, checkVars>>

\* Writer w takes op's locks and reads the store (or starts the three-step
\* PeekEntry -> AcquireCredLock -> VerifyPinned protocol for Design B key mutations).
Take(w, kind, k, by, c) ==
    IF UsesPin(kind, k, c)
      THEN PeekEntry(w, kind, k, by, c)
      ELSE /\ wop[w].kind = "none"
           /\ wphase[w] = "idle"
           /\ \A l \in OpLocks(kind, k, c) : lock[l] = None
           /\ lock' = [l \in Locks |-> IF l \in OpLocks(kind, k, c) THEN w ELSE lock[l]]
           /\ wop' = [wop EXCEPT ![w] = [kind |-> kind, k |-> k, by |-> by, c |-> c]]
           /\ wphase' = [wphase EXCEPT ![w] = "pinned"]
           /\ snap' = [snap EXCEPT ![w] = store]
           /\ snapIndex' = [snapIndex EXCEPT ![w] = index]

Begin(w, kind, k, by, c) ==
    /\ Take(w, kind, k, by, c)
    /\ acts' = IF kind = "signin" /\ Answers(k)
                 THEN [acts EXCEPT ![k] = @ + 1] ELSE acts
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, ckey, chosen, cst, lines, busy,
                   nextFam, spent, wanted, needs, reused, falseEnded, stalePin, envUsed, pkey, last, held, endKey,
                   checkVars>>

\* An environment or person event: Begin, counted.
BeginEnv(w, kind, k, by, c) ==
    /\ EnvOk
    /\ Take(w, kind, k, by, c)
    /\ envUsed' = envUsed + 1
    /\ acts' = IF kind = "signin" /\ Answers(k)
                 THEN [acts EXCEPT ![k] = @ + 1] ELSE acts
    /\ UNCHANGED <<store, entry, cred, famAcct, index, legacy, ckey, chosen, cst, lines, busy,
                   nextFam, spent, wanted, needs, reused, falseEnded, stalePin, pkey, last, held, endKey,
                   checkVars>>

\* Person: sign in for key k, in a chat or in a shell.
PersonSignInAction(k, by) ==
    LET w == IF by = Shell THEN Shell ELSE ProcOf[by]
    IN \E c \in SignInCreds(k) : BeginEnv(w, "signin", k, by, c)

\* Background renewal by a process that has a chat on a live key: one for
\* the key's chats in that process.
StartRenew(p, k) ==
    /\ Design # "B" \/ RenewScope = "key"
    /\ View(k).st = "live"
    /\ View(k).gen < MaxGen
    /\ \E c \in ChatsOf(p) : ckey[c] = k /\ Admitted(c)
    /\ Begin(p, "renew", k, None, CredOf(k))

\* RenewScope "chat": chat c renews its own copy of its key's tokens.
StartRenewChat(c) ==
    /\ Design = "B"
    /\ RenewScope = "chat"
    /\ Admitted(c)
    /\ View(ckey[c]).st = "live"
    /\ View(ckey[c]).gen < MaxGen
    /\ Begin(ProcOf[c], "renew", ckey[c], c, CredOf(ckey[c]))

\* The issuer refuses a renewal (an environment event).
StartRefusedRenewAction(p, k) ==
    /\ View(k).st = "live"
    /\ \E c \in ChatsOf(p) : ckey[c] = k /\ Admitted(c)
    /\ BeginEnv(p, "fail", k, None, CredOf(k))

\* Person: `fx logout` or `/logout` removes one key's login. In "B" a key
\* whose login is the old record, read in place or named by its entry
\* ("L"), signs out the old record itself (CommitOldRef).
PersonLogout(w, k) ==
    /\ w \in Procs \cup {Shell}
    /\ \/ /\ Visible(k)
          /\ BeginEnv(w, "logout", k, None, CredOf(k))
       \/ /\ Design = "B"
          /\ legacy.k = k
          /\ ~Visible(k)
          /\ BeginEnv(w, "logout", k, None, LegacyCred)

\* A team reaches its limit: the process that saw it records it.
StartLimit(p, k) ==
    /\ WithLimit
    /\ LiveFor(k)
    /\ \E c \in ChatsOf(p) : ckey[c] = k /\ Admitted(c)
    /\ BeginEnv(p, "limit", k, None, None)

\* A new fx finds a login in the old record and moves it, in "B" into a
\* credential of its own. Only design "A" and the planted bugs move it: fx
\* reads it in place (LegacyServe, StartLegacyRenew).
StartMigrate(p) ==
    /\ WithLegacy
    /\ Design # "current"
    /\ Design = "B" => (MoveLegacy \/ CopyLegacy)
    /\ ~KeyedInOldItem
    /\ legacy.k # None
    /\ \E c \in (IF Design = "B" THEN OwnFree ELSE {None}) :
         Begin(p, "migrate", legacy.k, None, c)

\* "B": a new fx with a chat on the old record's key, which the store holds
\* no login of, renews the record in place under auth.lock, as old fx does.
StartLegacyRenew(p) ==
    /\ Design = "B"
    /\ WithLegacy
    /\ legacy.k # None
    /\ ~legacy.ended
    /\ legacy.gen < MaxGen
    /\ ~Visible(legacy.k)
    /\ \E c \in ChatsOf(p) : ckey[c] = legacy.k /\ Admitted(c)
    /\ Begin(p, "oldrefresh", None, None, None)

\* The old fx signs in, or renews the login in its record (the issuer
\* refuses an ended one: nothing changes). With WithAccountCheck its sign-in
\* is to any account (op.c), and so a new token family of that account.
OldSignInAccts(kind) ==
    IF kind = "oldsignin" /\ WithAccountCheck THEN Accounts ELSE {None}

StartOld(kind, k) ==
    /\ WithLegacy
    /\ Design # "current"
    /\ kind = "oldrefresh" => legacy.k # None /\ ~legacy.ended
    /\ \E a \in OldSignInAccts(kind) : BeginEnv(Old, kind, k, None, a)

\* WithAccountCheck: the old fx switches its record to another team of the
\* same login (same tokens), under auth.lock.
StartOldTeam(k) ==
    /\ Design = "B"
    /\ WithLegacy
    /\ WithAccountCheck
    /\ legacy.k \notin {None, k}
    /\ ~legacy.ended
    /\ BeginEnv(Old, "oldteam", k, None, None)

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
              /\ legacy' = [k |-> k, fam |-> nextFam, gen |-> 0, ended |-> FALSE, chk |-> None]
              /\ nextFam' = nextFam + 1
              \* The planted bug: the keyed store kept the old record's name,
              \* so the old fx writes one login over all of them.
              /\ store' = IF KeyedInOldItem
                            THEN [j \in Keys |-> IF j = k THEN [st |-> "live", fam |-> nextFam, gen |-> 0] ELSE Absent]
                            ELSE store
              /\ index' = IF KeyedInOldItem THEN {k} ELSE index
              /\ UNCHANGED <<wanted, ckey, chosen, needs, spent, reused>>
         [] op.kind = "oldrefresh" ->
              /\ IF legacy.k # None /\ ~legacy.ended /\ legacy.gen < MaxGen
                   THEN LET r == Redeem(legacy.k, legacy.fam, legacy.gen)
                        IN /\ legacy' = [legacy EXCEPT !.gen = @ + 1]
                           /\ spent' = r.spent
                           /\ reused' = (reused \/ r.reuse)
                   ELSE UNCHANGED <<legacy, spent, reused>>
              /\ UNCHANGED <<store, index, nextFam, wanted, ckey, chosen, needs>>

\* "B", WithAccountCheck: process w renews the old record, in place
\* (StartLegacyRenew) or for a key whose entry names "L", while it has no
\* account to compare and the record names none: under the record's lock it
\* asks the issuer the account of the fresh token and saves it in the record
\* and its process (credentials.zig learnOldLoginAccount, useOldLogin).
RenewLearns(w) ==
    LET op == wop[w]
    IN /\ WithAccountCheck
       /\ w \in Procs
       /\ legacy.k # None /\ ~legacy.ended /\ legacy.gen < MaxGen
       /\ legacy.chk = None
       /\ oldAcct[w] = None
       /\ \/ op.kind = "oldrefresh"
          \/ op.kind = "renew" /\ op.c = LegacyCred /\ entryAcct[op.k] = None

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
              \* once no listed entry uses it (unfileLogin checks the entry
              \* still points at the locked credential).
              /\ IF entry[k].cred = c \/ SkipVerifyPinned
                   THEN /\ entry' = [entry EXCEPT ![k] = EntryNone]
                        /\ index' = IndexWithout(w, k)
                        /\ cred' = IF \E j \in index' : j # k /\ entry[j].cred = c
                                     THEN cred ELSE [cred EXCEPT ![c] = Absent]
                        /\ wanted' = wanted \ {k}
                        /\ needs' = [needs EXCEPT ![k] = @ + 1]
                        /\ last' = IF last = k THEN None ELSE last
                   ELSE UNCHANGED <<entry, index, cred, wanted, needs, last>>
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
              \* Old fx's rewrite drops the account a new fx checked (chk).
              /\ legacy' = [k |-> k, fam |-> nextFam, gen |-> 0, ended |-> FALSE, chk |-> None]
              /\ nextFam' = nextFam + 1
              /\ famAcct' = IF c \in Accounts THEN [famAcct EXCEPT ![nextFam] = c] ELSE famAcct
              /\ UNCHANGED <<cred, entry, index, wanted, ckey, chosen, needs, spent, reused, pkey, last, held, endKey,
                             cst, lines>>
         [] op.kind = "oldrefresh" ->
              \* Old fx's renewal drops chk; a new fx's (StartLegacyRenew)
              \* keeps it, or learns it (RenewLearns).
              /\ IF legacy.k # None /\ ~legacy.ended /\ legacy.gen < MaxGen
                   THEN LET r == Redeem(legacy.k, legacy.fam, legacy.gen)
                        IN /\ legacy' = [legacy EXCEPT !.gen = @ + 1,
                                                       !.chk = IF w = Old THEN None
                                                               ELSE IF RenewLearns(w) THEN famAcct[legacy.fam]
                                                               ELSE @]
                           /\ spent' = r.spent
                           /\ reused' = (reused \/ r.reuse)
                   ELSE UNCHANGED <<legacy, spent, reused>>
              /\ UNCHANGED <<cred, entry, index, famAcct, nextFam, wanted, ckey, chosen, needs, pkey, last, held, endKey,
                             cst, lines>>
         [] op.kind = "oldteam" ->
              \* Old fx switches its record's team: same tokens, chk dropped.
              /\ legacy' = IF legacy.k # None /\ ~legacy.ended
                             THEN [legacy EXCEPT !.k = k, !.chk = None] ELSE legacy
              /\ UNCHANGED <<cred, entry, index, famAcct, nextFam, wanted, ckey, chosen, needs, spent, reused, pkey, last,
                             held, endKey, cst, lines>>

\* "B": an op on a key whose login is the old record ("L"), under auth.lock,
\* which old fx takes too. A renewal re-reads the record under that lock and
\* renews it once in place, for every key on "L" and for old fx: one copy of
\* the tokens, so no refresh token is redeemed twice. A refusal ends the
\* record's login for every key on "L" and for old fx, whose own renewal the
\* issuer refuses as well; the record stays, so old fx's next sign-in
\* replaces it and the keys on "L" read that login. A person's sign-out of a
\* key on "L" unfiles it and every key on "L" and removes the record: the one
\* way a new fx removes it (OldLoginKept). A sign-in never takes "L": it
\* files the key on its account's credential (CommitKeyed) and leaves the
\* record alone.
CommitOldRef(w) ==
    LET op == wop[w]
        k == op.k
        onOld == {j \in Keys : entry[j].cred = LegacyCred}
        live == legacy.k # None /\ ~legacy.ended
    IN CASE op.kind = "renew" ->
              /\ IF live /\ legacy.gen < MaxGen
                   THEN LET r == Redeem(k, legacy.fam, legacy.gen)
                            new == [fam |-> legacy.fam, gen |-> legacy.gen + 1]
                        IN /\ legacy' = [legacy EXCEPT !.gen = new.gen,
                                                       !.chk = IF RenewLearns(w) THEN famAcct[legacy.fam] ELSE @]
                           /\ spent' = r.spent
                           /\ reused' = (reused \/ r.reuse)
                           /\ held' = IF op.by \in Chats THEN [held EXCEPT ![op.by] = new] ELSE held
                   ELSE UNCHANGED <<legacy, spent, reused, held>>
              /\ ckey' = IF RenewMovesOther
                           THEN [x \in Chats |-> IF ProcOf[x] = w THEN k ELSE ckey[x]]
                           ELSE ckey
              /\ UNCHANGED <<cred, entry, index, famAcct, nextFam, wanted, chosen, needs, pkey, last,
                             endKey, cst, lines>>
         [] op.kind = "fail" ->
              /\ IF live
                   THEN LET other(x) == EndedReachesOther /\ ProcOf[x] = w /\ ckey[x] # k
                        IN /\ legacy' = [legacy EXCEPT !.ended = TRUE]
                           /\ needs' = [j \in Keys |-> IF j \in onOld THEN needs[j] + 1 ELSE needs[j]]
                           /\ cst' = [x \in Chats |-> IF other(x) THEN "wait_ended" ELSE cst[x]]
                           /\ lines' = [x \in Chats |-> IF other(x) THEN 1 ELSE lines[x]]
                           /\ endKey' = [x \in Chats |-> IF other(x) THEN k ELSE endKey[x]]
                   ELSE UNCHANGED <<legacy, needs, cst, lines, endKey>>
              /\ UNCHANGED <<cred, entry, index, famAcct, nextFam, wanted, ckey, chosen, spent, reused,
                             pkey, last, held>>
         [] op.kind = "logout" ->
              LET gone == onOld \cup {k}
              IN /\ IF entry[k].cred \in {LegacyCred, None} \/ SkipVerifyPinned
                      THEN /\ entry' = [j \in Keys |-> IF j \in gone THEN EntryNone ELSE entry[j]]
                           /\ index' = (IF StaleIndex THEN snapIndex[w] ELSE index) \ gone
                           /\ legacy' = NoRecord
                           /\ wanted' = wanted \ gone
                           /\ needs' = [j \in Keys |-> IF j \in gone THEN needs[j] + 1 ELSE needs[j]]
                           /\ last' = IF last \in gone THEN None ELSE last
                      ELSE UNCHANGED <<entry, index, legacy, wanted, needs, last>>
                 /\ UNCHANGED <<cred, famAcct, nextFam, ckey, chosen, spent, reused, pkey, held,
                                endKey, cst, lines>>

\* What a commit does to the account checks: an entry that stops naming "L"
\* drops its account, and a sign-in in a chat forgets its process's account
\* and team of the old login and resumes its paused chats
\* (forgetProcessOldLogin in oauth_session.zig saveNewLogin).
\* A renewal of the old record by process w notes the account the record
\* names, learned now (RenewLearns) or checked before, when w has none and
\* its entry's agrees (useOldLogin); an in-place one notes the team too.
CommitChecks(w) ==
    LET op == wop[w]
        forget == Design = "B" /\ op.kind = "signin" /\ op.by \in Chats
        p == IF forget THEN ProcOf[op.by] ELSE None
        inPlace == WithAccountCheck /\ w \in Procs /\ op.kind = "oldrefresh"
        onOld == inPlace \/ (WithAccountCheck /\ w \in Procs /\ op.kind = "renew" /\ op.c = LegacyCred)
        named == IF RenewLearns(w) THEN famAcct[legacy.fam] ELSE legacy.chk
        notes == /\ onOld /\ legacy.k # None /\ ~legacy.ended
                 /\ oldAcct[w] = None /\ named # None
                 /\ (inPlace \/ entryAcct[op.k] \in {None, named})
    IN /\ entryAcct' = [j \in Keys |-> IF entry'[j].cred = LegacyCred THEN entryAcct[j] ELSE None]
       /\ pickAcct' = [j \in Keys |-> IF entry'[j].cred = LegacyCred THEN pickAcct[j] ELSE None]
       /\ oldAcct' = IF forget THEN [oldAcct EXCEPT ![p] = None]
                     ELSE IF notes THEN [oldAcct EXCEPT ![w] = named]
                     ELSE oldAcct
       /\ oldTeam' = IF forget THEN [oldTeam EXCEPT ![p] = None]
                     ELSE IF inPlace /\ legacy.k # None /\ ~legacy.ended THEN [oldTeam EXCEPT ![w] = legacy.k]
                     ELSE oldTeam
       /\ paused' = IF forget THEN paused \ ChatsOf(p) ELSE paused
       /\ sentAcct' = IF forget THEN [c \in Chats |-> IF ProcOf[c] = p THEN None ELSE sentAcct[c]] ELSE sentAcct
       \* A sign-in in the process gives its chats the person's login: a kept
       \* turn token is bound to the old record's account no longer.
       /\ boundAcct' = IF forget THEN [c \in Chats |-> IF ProcOf[c] = p THEN None ELSE boundAcct[c]] ELSE boundAcct
       /\ UNCHANGED <<acctSwitch, teamSwitch, keptSend, turn>>

Commit(w) ==
    /\ wop[w].kind # "none"
    /\ wphase[w] = "pinned"
    /\ IF Design = "B"
         THEN /\ IF wop[w].c = LegacyCred THEN CommitOldRef(w) ELSE CommitKeyed(w)
              /\ UNCHANGED store
         ELSE CommitStore(w) /\ UNCHANGED <<entry, cred, famAcct, pkey, last, held, endKey, cst, lines>>
    /\ lock' = Release(w)
    /\ wop' = [wop EXCEPT ![w] = NoOp]
    /\ wphase' = [wphase EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<snap, snapIndex, busy, acts, falseEnded, stalePin, envUsed>>
    /\ CommitChecks(w)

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
    /\ UNCHANGED <<checkVars, store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, ckey,
                   chosen, busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin, envUsed, pkey, last, held>>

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
    /\ UNCHANGED <<checkVars, entry, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, ckey, chosen, busy,
                   nextFam, spent, wanted, needs, acts, reused, stalePin, envUsed, pkey, last, held>>

\* The limit's reset time comes.
Reset(k) ==
    /\ WithLimit
    /\ View(k).st = "limited"
    /\ IF Design = "B"
         THEN /\ entry' = [entry EXCEPT ![k].limited = FALSE]
              /\ UNCHANGED store
         ELSE /\ store' = [store EXCEPT ![k].st = "live"]
              /\ UNCHANGED entry
    /\ UNCHANGED <<checkVars, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, ckey, chosen, cst,
                   lines, busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin, envUsed, pkey, last, held, endKey>>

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
    /\ UNCHANGED <<checkVars, store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, busy,
                   nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin, pkey, last, held>>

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
    /\ UNCHANGED <<checkVars, store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, busy,
                   nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin, pkey, last, held>>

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
    /\ UNCHANGED <<checkVars, store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex,
                   busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin, held>>

\* "B", WithAccountCheck: chat c's login is the old record's, by an entry
\* that names it ("L"), or read in place: the store holds no login of c's
\* key, and the record names c's key or its process took the record in place
\* under c's key before an older fx moved it (oauth_session.zig
\* checkOldRecordForProcess, OldLoginTeam).
EntryOnOld(c) == entry[ckey[c]].cred = LegacyCred /\ ckey[c] \in index
InPlace(c) ==
    /\ ~EntryOnOld(c)
    /\ ~Visible(ckey[c])
    /\ legacy.k = ckey[c] \/ oldTeam[ProcOf[c]] = ckey[c]
OnOld(c) == legacy.k # None /\ ~legacy.ended /\ (EntryOnOld(c) \/ InPlace(c))
\* The account c's login was checked as: its process's, else its entry's.
Expected(c) ==
    IF oldAcct[ProcOf[c]] # None THEN oldAcct[ProcOf[c]]
    ELSE IF EntryOnOld(c) THEN entryAcct[ckey[c]]
    ELSE None
SameTeam(c) == EntryOnOld(c) \/ legacy.k = ckey[c]
\* checkOldLogin(record_account, expected, same_team), with oldLoginCheck's
\* learn: a chat with nothing to compare, on a record of its own team that
\* names no checked account, uses it as it is. A chat on an entry whose
\* account and its process's are both known and differ is "changed"
\* (checkOldRecordEntry, StoreMutation.oldLoginCheck): with a key per chat,
\* another chat of the process can have learned another account on the
\* record, and the entry's team was picked for its own. Planted bug
\* ProcessAccountFirst: the process's account wins, as fx did first.
AccountsDiffer(c) ==
    /\ EntryOnOld(c)
    /\ entryAcct[ckey[c]] # None
    /\ oldAcct[ProcOf[c]] \notin {None, entryAcct[ckey[c]]}

OldUse(c) ==
    LET exp == Expected(c)
    IN IF ~ProcessAccountFirst /\ AccountsDiffer(c) THEN "changed"
       ELSE IF exp = None
         THEN IF ~SameTeam(c) THEN "changed"
              ELSE IF legacy.chk = None THEN "learn"
              ELSE "use"
       ELSE IF legacy.chk = exp THEN "use"
       ELSE IF legacy.chk = None THEN (IF TrustMissingAccount THEN "use" ELSE "verify")
       ELSE "changed"

\* The account step's outcomes, under auth.lock: renews, the renewals in
\* place it made, and named, whether the issuer's userinfo named the account
\* of the last token. It renews first when the token expired. A real check
\* (verify) that userinfo refuses renews once more, saved in place for old
\* fx, and asks again (checkOldLoginAccount); a second refusal, or no
\* account named, is not named. A learn never renews to retry. Within MaxGen.
AccountStep(verify) ==
    LET answers == {"named", "refused", "none"}
        retry(e, o1) == verify /\ o1 = "refused" /\ legacy.gen + e < MaxGen
    IN {[renews |-> e + (IF retry(e, o1) THEN 1 ELSE 0),
         named |-> IF retry(e, o1) THEN o2 = "named" ELSE o1 = "named"] :
          e \in (IF legacy.gen < MaxGen THEN {0, 1} ELSE {0}), o1 \in answers, o2 \in answers}
NoAccountStep == {[renews |-> 0, named |-> TRUE]}
\* The refresh tokens n renewals of the record redeem, in order.
StepRedeems(n) == {<<None, legacy.fam, legacy.gen + i>> : i \in {j \in 0..2 : j < n}}

\* "B", WithAccountCheck: chat c sends with the old record's login, in one
\* step under auth.lock (credentials.zig refreshFxLoginCredentialSteps). On
\* "use" it sends; on "learn" it sends as it is, asks no one, and learns
\* nothing (a read never learns the account: only this process's renewal
\* does, RenewLearns). On "verify" it asks the issuer whose tokens they are
\* (AccountStep): the issuer may refuse twice or name no account, and the
\* chat is paused; it names an account, which fx saves in the record
\* (saveOldAccount), and the chat sends when it is the expected one, else is
\* paused and the record keeps old fx's login. On "changed" it is paused. It
\* sends under its own team; a send of the process that took the record in
\* place under that team sets oldTeam (noteProcessOldTeam), also a "learn"
\* one. A checked send ("use", or "verify" with the same account) records
\* the account the chat sent with (sentAcct). The token it sends is its
\* turn's (turn). Send starts a turn; TurnRenew takes the saved login in the
\* middle of one (midTurn), and a pause there stops the turn.
\* Planted bugs: SkipAccountCheck sends whatever the record holds, under the
\* record's team; MismatchDropsRecord drops the record on another account;
\* SendRecordTeam sends under the record's team.
SendStep(c, midTurn) ==
    /\ Design = "B"
    /\ WithAccountCheck
    /\ cst[c] = "run"
    /\ Admitted(c)
    /\ c \notin paused
    /\ OnOld(c)
    /\ lock["auth"] = None
    /\ LET p == ProcOf[c]
           actual == famAcct[legacy.fam]
           exp == Expected(c)
           use == IF SkipAccountCheck THEN "use" ELSE OldUse(c)
           asks == use = "verify"
           team == IF SkipAccountCheck \/ (SendRecordTeam /\ InPlace(c)) THEN legacy.k ELSE ckey[c]
       IN \E step \in (IF asks THEN AccountStep(TRUE) ELSE NoAccountStep) :
            LET named == step.named
                burnt == StepRedeems(step.renews)
                sends == use \in {"use", "learn"} \/ (asks /\ named /\ actual = exp)
                checked == sends /\ use # "learn"
                found == [legacy EXCEPT !.gen = @ + step.renews,
                                        !.chk = IF asks /\ named THEN actual ELSE @]
            IN /\ legacy' = IF asks /\ named /\ ~sends /\ MismatchDropsRecord THEN NoRecord ELSE found
               /\ spent' = spent \cup burnt
               /\ reused' = (reused \/ burnt \cap spent # {})
               /\ paused' = IF sends THEN paused ELSE paused \cup {c}
               /\ sentAcct' = IF checked THEN [sentAcct EXCEPT ![c] = actual] ELSE sentAcct
               \* A chat on an entry that a pick filed knowing its account counts
               \* as checked for that account; a turn whose token a model pick
               \* kept never takes another account's token in the middle of it.
               /\ acctSwitch' = (acctSwitch \/ (sends /\ sentAcct[c] \notin {None, actual})
                                 \/ (sends /\ EntryOnOld(c) /\ pickAcct[ckey[c]] \notin {None, actual})
                                 \/ (midTurn /\ sends /\ boundAcct[c] \notin {None, actual}))
               /\ teamSwitch' = (teamSwitch \/ (sends /\ team # chosen[c]))
               /\ keptSend' = (keptSend \/ (sends /\ InPlace(c) /\ team # legacy.k))
               /\ oldAcct' = IF checked /\ oldAcct[p] = None
                               THEN [oldAcct EXCEPT ![p] = IF exp # None THEN exp ELSE actual]
                               ELSE oldAcct
               /\ oldTeam' = IF sends /\ InPlace(c) /\ legacy.k = ckey[c]
                               THEN [oldTeam EXCEPT ![p] = ckey[c]] ELSE oldTeam
               /\ turn' = IF sends
                            THEN [turn EXCEPT ![c] = [on |-> TRUE, fam |-> legacy.fam]]
                          ELSE IF midTurn THEN [turn EXCEPT ![c].on = FALSE]
                          ELSE turn
               /\ boundAcct' = IF midTurn /\ sends THEN boundAcct ELSE [boundAcct EXCEPT ![c] = None]
    /\ UNCHANGED <<store, entry, cred, famAcct, index, lock, wop, wphase, snap, snapIndex, ckey, chosen, cst,
                   lines, pkey, last, held, endKey, busy, nextFam, wanted, needs, acts, falseEnded, stalePin,
                   envUsed, entryAcct, pickAcct>>

Send(c) == SendStep(c, FALSE)

\* "B", WithAccountCheck: in the middle of chat c's turn, fx takes the saved
\* login in place of the turn's token: the provider answered 401 for it and
\* the saved login now holds another token (orchestrator.zig
\* refreshGatewayCredentialForJobPinned, which proves no account), a refresh before
\* a request, or the stored sign-in watch. Only the old login's own check
\* (checkOldLogin) stands between: a process with no account to compare takes
\* the record as it is. Modeled for a turn whose token a model pick kept
\* (boundAcct): for another turn it takes what a Send takes, which Send
\* covers, and the states it adds would make the check too slow.
\* A turn's token is kept by family: a renewal within one family is one
\* account, so only a change of family (an older fx's sign-in) can bring
\* another account, and a turn's pick and renewal run on that.
TurnRenew(c) ==
    /\ boundAcct[c] # None
    /\ turn[c].on
    /\ legacy.fam # turn[c].fam
    /\ SendStep(c, TRUE)

\* "B", WithAccountCheck: the root model pick after a 404 of chat c's turn
\* (orchestrator.zig refreshGatewayCredentialForJobPinned), in one step under
\* auth.lock. It reads the login again without asking the issuer ("use" or
\* "learn"), and the record now holds another token than the turn's (an
\* older fx renewed it, or signed in again). fx asks the issuer's userinfo
\* the account of the turn's own token (credentials.zig sameFxLoginAccount),
\* which it may not name (expired or refused at the issuer, no userinfo, an
\* outage, a host without the hook); when it does and the process has no
\* account to compare ("learn"), that account becomes the process's, in
\* memory only (StoreMutation.noteTurnAccount: the record's own tokens can be
\* another account's, so its fx_account stays), and the chat counts as
\* checked for it (sentAcct). Then the new token's account
\* (TurnAccountProof):
\*   same      both named and equal: the new token replaces the turn's;
\*   bound     the turn's account named and the process's old-login account
\*             (turn_bound): the turn keeps its own token, as
\*             every later read of the record is checked against that
\*             account, so a 401 renewal (TurnRenew) pauses on another
\*             account (boundAcct);
\*   unproven  otherwise: the turn stops and sends nothing; the prompt is
\*             restored.
\* A check of the record against the process's account proves nothing for
\* the turn: that account can be one the process learned elsewhere. Planted
\* bugs: TrustProcessCheck takes a token the read matched with the process's
\* account (the removed account_checked) without asking; LearnFromRecordToken
\* notes the record token's account in the process; AdoptOnNoAnswer takes the
\* new token when userinfo does not name both accounts; MarkRecordFromTurn
\* saves the turn's account as the record's fx_account; KeepUnboundTurnToken
\* keeps the turn's token when its account is unknown (vercel-labs/fx
\* security finding 286); KeepWhenProcessDiffers keeps it when the process's
\* account is another.
TurnPick(c) ==
    /\ Design = "B"
    /\ WithAccountCheck
    /\ cst[c] = "run"
    /\ Admitted(c)
    /\ c \notin paused
    /\ OnOld(c)
    /\ lock["auth"] = None
    /\ turn[c].on
    /\ legacy.fam # turn[c].fam
    /\ LET p == ProcOf[c]
           use0 == OldUse(c)
           actual == famAcct[legacy.fam]
           turnAcct == famAcct[turn[c].fam]
           \* The read matched the process's account (account_checked, removed).
           matched == use0 = "use" /\ Expected(c) # None
           onEntry == EntryOnOld(c) /\ pickAcct[ckey[c]] \notin {None, actual}
       IN /\ use0 \in {"use", "learn"}
          /\ \E turnNamed \in BOOLEAN, newNamed \in BOOLEAN :
               LET trusted == TrustProcessCheck /\ matched
                   asked == ~trusted
                   both == turnNamed /\ newNamed
                   learns == asked /\ turnNamed /\ use0 = "learn"
                   learnt == IF LearnFromRecordToken THEN actual ELSE turnAcct
                   proc == IF learns THEN learnt ELSE oldAcct[p]
                   adopt == trusted \/ (asked /\ both /\ actual = turnAcct) \/ (asked /\ AdoptOnNoAnswer /\ ~both)
                   bound == asked /\ turnNamed /\ proc = turnAcct
                   keep == ~adopt /\ (bound \/ (KeepUnboundTurnToken /\ ~turnNamed)
                                      \/ (KeepWhenProcessDiffers /\ turnNamed /\ proc \notin {None, turnAcct}))
                   stop == ~adopt /\ ~keep
               IN /\ oldAcct' = IF learns THEN [oldAcct EXCEPT ![p] = learnt] ELSE oldAcct
                  /\ sentAcct' = IF learns THEN [sentAcct EXCEPT ![c] = turnAcct] ELSE sentAcct
                  /\ legacy' = IF learns /\ MarkRecordFromTurn THEN [legacy EXCEPT !.chk = turnAcct] ELSE legacy
                  /\ turn' = IF adopt THEN [turn EXCEPT ![c] = [on |-> TRUE, fam |-> legacy.fam]]
                             ELSE IF stop THEN [turn EXCEPT ![c].on = FALSE]
                             ELSE turn
                  /\ boundAcct' = IF keep THEN [boundAcct EXCEPT ![c] = turnAcct]
                                  ELSE IF stop THEN [boundAcct EXCEPT ![c] = None]
                                  ELSE boundAcct
                  \* A turn's pick never takes another account's token than the
                  \* turn's own.
                  /\ acctSwitch' = (acctSwitch \/ sentAcct[c] \notin {None, turnAcct}
                                    \/ (adopt /\ (actual # turnAcct \/ onEntry)))
    /\ UNCHANGED <<store, entry, cred, famAcct, index, lock, wop, wphase, snap, snapIndex, ckey, chosen, cst,
                   lines, pkey, last, held, endKey, busy, nextFam, wanted, needs, acts, falseEnded, stalePin,
                   envUsed, entryAcct, pickAcct, paused, teamSwitch, keptSend, oldTeam, spent, reused>>

\* Person, "B": pick another team of the same account on a working login
\* (`fx teams`, the picker after a sign-in). The new entry points at the
\* same credential, in one step under the index lock, and the chat moves to
\* it; no token is copied.
\* A chat on the old record, read in place (OnOldRecord), picks the same way:
\* its own key and the picked key get entries that name the old record ("L")
\* and the record stays as it is, so the other chats on the record's key, in
\* any process, go on with it, and old fx too. A picked key that holds a
\* login of its own in the store keeps it. The person keeps both teams: the
\* record's, which the other chats use, and the picked one (wanted). With the
\* planted bug PickRewritesLegacy the pick rewrites the record's key to k, as
\* fx did before: the record's key loses its login (NoLostLogin).
\* WithAccountCheck: before the team list, under the record's lock, the pick
\* readies the old record's login (credentials.zig readyOldLoginForPick,
\* login_flow.zig loadTeamSelection): "changed" refuses the pick and pauses
\* the chat; "verify" checks (checkOldLoginAccount, AccountStep: a refusal
\* renews once and asks again), and a second refusal, no account named, or
\* another account refuses it; "learn" asks the issuer the account
\* (learnOldLoginAccount, best effort: the issuer may name none, and a
\* refusal renews nothing) and saves it in the record and the process. Each
\* renews first when the token expired. The entries the pick files keep the record's account, else
\* the chat's entry's, else the process's (oldRecordEntryAccount); pickAcct
\* keeps, as a ghost, the account the pick knew or could learn. The select
\* step saves only while the record holds the same tokens
\* (sameCredentialState), so the pick is one step here. Planted bug
\* PickSkipsLearn: the pick files the entries without learning the account
\* when it could.
OnOldRecord(c) ==
    /\ legacy.k # None
    /\ ~legacy.ended
    /\ ckey[c] = legacy.k
    /\ ~Visible(legacy.k)

\* The entries a team pick of chat c for key k files, and the record after
\* the pick's account step (rec), the process's account after it (mem), and
\* the account the pick knew or could learn (known).
PickFiles(c, k, rec, mem, known) ==
    IF OnOldRecord(c)
      THEN /\ IF PickRewritesLegacy
                THEN /\ legacy' = [rec EXCEPT !.k = k]
                     /\ UNCHANGED <<entry, index, entryAcct, pickAcct>>
                ELSE LET filed(j) == j = ckey[c] \/ (j = k /\ ~Visible(k))
                     IN /\ entry' = [j \in Keys |->
                                      IF filed(j) THEN [cred |-> LegacyCred, limited |-> FALSE] ELSE entry[j]]
                        /\ index' = index \cup {ckey[c], k}
                        \* saveOldRecordLogin: oldRecordEntryAccount(record, null)
                        /\ entryAcct' = [j \in Keys |->
                                          IF filed(j) THEN IF rec.chk # None THEN rec.chk ELSE mem
                                          ELSE entryAcct[j]]
                        /\ pickAcct' = [j \in Keys |-> IF filed(j) THEN known ELSE pickAcct[j]]
                        /\ legacy' = rec
           /\ wanted' = wanted \cup {ckey[c], k}
           /\ UNCHANGED cred
      ELSE /\ LET src == entry[ckey[c]].cred
              IN IF TeamPickCopies
                   THEN \E o \in OwnFree :
                          /\ cred' = [cred EXCEPT ![o] = CredRec(src)]
                          /\ entry' = [entry EXCEPT ![k] = [cred |-> o, limited |-> FALSE]]
                          /\ entryAcct' = [entryAcct EXCEPT ![k] = None]
                          /\ pickAcct' = [pickAcct EXCEPT ![k] = None]
                   ELSE /\ entry' = [entry EXCEPT ![k] = [cred |-> src, limited |-> FALSE]]
                        \* KeyMutation.entryFor: the record's, else the entry's, else the process's
                        /\ entryAcct' = [entryAcct EXCEPT ![k] =
                                          IF src # LegacyCred THEN None
                                          ELSE IF rec.chk # None THEN rec.chk
                                          ELSE IF entryAcct[ckey[c]] # None THEN entryAcct[ckey[c]]
                                          ELSE mem]
                        /\ pickAcct' = [pickAcct EXCEPT ![k] = IF src = LegacyCred THEN known ELSE None]
                        /\ UNCHANGED cred
           /\ index' = index \cup {k}
           /\ wanted' = wanted \cup {k}
           /\ legacy' = rec

TeamPick(c, k) ==
    /\ Design = "B"
    /\ EnvOk
    /\ cst[c] = "run"
    /\ k # ckey[c]
    /\ AcctOf[k] = AcctOf[ckey[c]]
    /\ Admitted(c)
    /\ (LiveFor(ckey[c]) /\ ~IsIsolatedGrant(ckey[c])) \/ OnOldRecord(c)
    /\ LET p == ProcOf[c]
           checks == WithAccountCheck /\ OnOld(c)
           use0 == IF checks THEN OldUse(c) ELSE "use"
           asks == use0 \in {"verify", "learn"}
       IN /\ checks => c \notin paused
          /\ \E step \in (IF asks THEN AccountStep(use0 = "verify") ELSE NoAccountStep) :
               LET actual == famAcct[legacy.fam]
                   named == step.named
                   burnt == StepRedeems(step.renews)
                   learns == use0 = "learn" /\ named /\ ~PickSkipsLearn
                   checked == use0 = "verify" /\ named
                   ok == use0 \in {"use", "learn"} \/ (checked /\ actual = Expected(c))
                   chkNow == IF checked \/ learns THEN actual ELSE legacy.chk
                   ready == [legacy EXCEPT !.gen = @ + step.renews, !.chk = chkNow]
                   \* useOldLogin notes the record's account in the process.
                   mem == IF chkNow # None THEN chkNow ELSE oldAcct[p]
                   known == IF checks /\ (use0 # "learn" \/ named) THEN actual ELSE None
               IN /\ spent' = spent \cup burnt
                  /\ reused' = (reused \/ burnt \cap spent # {})
                  /\ IF ~ok
                       THEN /\ legacy' = ready
                            /\ paused' = paused \cup {c}
                            /\ UNCHANGED <<entry, index, cred, wanted, entryAcct, pickAcct, oldAcct, ckey, chosen,
                                           pkey, cst, lines, endKey, last>>
                       ELSE /\ oldAcct' = IF checks THEN [oldAcct EXCEPT ![p] = mem] ELSE oldAcct
                            /\ UNCHANGED paused
                            /\ PickFiles(c, k, ready, mem, known)
                            /\ PickMove(c, k)
                            /\ last' = k
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<store, famAcct, lock, wop, wphase, snap, snapIndex, busy, nextFam,
                   needs, acts, falseEnded, stalePin, held,
                   oldTeam, sentAcct, acctSwitch, teamSwitch, keptSend, turn, boundAcct>>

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
    /\ UNCHANGED <<checkVars, store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, cst,
                   lines, busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin, last, held,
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
    /\ UNCHANGED <<checkVars, store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, busy,
                   nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin, pkey, last, held>>

\* "B": the store cannot open, or holds no login of the old record's key, so
\* a new fx reads the old record in place. It serves chat c only when the
\* record's key is c's own key (team, and account where known): c goes on
\* with the record's login. With the planted bug it serves a chat on any
\* key, which then sends under the record's key (NoSilentMove).
LegacyServe(c) ==
    /\ Design = "B"
    /\ legacy.k # None
    /\ ~legacy.ended
    /\ StoreItem \in busy \/ ~Visible(legacy.k)
    /\ LegacyFallbackAnyKey \/ legacy.k = ckey[c]
    /\ Admitted(c)
    /\ ckey[c] # legacy.k \/ cst[c] # "run"
    /\ ckey' = [ckey EXCEPT ![c] = legacy.k]
    /\ cst' = [cst EXCEPT ![c] = "run"]
    /\ lines' = [lines EXCEPT ![c] = 0]
    /\ endKey' = [endKey EXCEPT ![c] = None]
    /\ UNCHANGED <<checkVars, store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, chosen,
                   busy, nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin, envUsed, pkey, last, held>>

\* The Keychain times out one read of an item, and later answers again. In
\* "B" only a credential some entry uses is read, and the store itself can
\* fail to open.
KeychainBusy(i) ==
    /\ EnvOk
    /\ i \notin busy
    /\ Design = "B" => (i = StoreItem \/ \E k \in Keys : entry[k].cred = i)
    /\ busy' = busy \cup {i}
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<checkVars, store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, ckey,
                   chosen, cst, lines, nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin, pkey, last, held, endKey>>

KeychainBack(i) ==
    /\ i \in busy
    /\ busy' = busy \ {i}
    /\ UNCHANGED <<checkVars, store, entry, cred, famAcct, index, legacy, lock, wop, wphase, snap, snapIndex, ckey,
                   chosen, cst, lines, nextFam, spent, wanted, needs, acts, reused, falseEnded, stalePin,
                   envUsed, pkey, last, held, endKey>>

Next ==
    \/ \E k \in Keys, by \in Chats \cup {Shell} : PersonSignInAction(k, by)
    \/ \E p \in Procs, k \in Keys : StartRenew(p, k) \/ StartRefusedRenewAction(p, k) \/ StartLimit(p, k)
    \/ \E w \in Procs \cup {Shell}, k \in Keys : PersonLogout(w, k)
    \/ \E p \in Procs : StartMigrate(p) \/ StartLegacyRenew(p) \/ Watch(p)
    \/ \E k \in Keys : StartOld("oldsignin", k) \/ StartOldTeam(k) \/ Reset(k)
    \/ StartOld("oldrefresh", None)
    \/ \E w \in Writers : AcquireCredLock(w) \/ VerifyPinned(w) \/ Commit(w)
    \/ \E c \in Chats : Stop(c) \/ LegacyServe(c) \/ StartRenewChat(c) \/ NewChat(c) \/ Send(c) \/ TurnRenew(c) \/ TurnPick(c)
    \/ \E c \in Chats, k \in Keys : SwitchOne(c, k) \/ Setup(c, k) \/ TeamPick(c, k) \/ Resume(c, k)
    \/ \E k \in Keys : \E from \in Keys : SwitchAll(from, k)
    \/ \E i \in Items : KeychainBusy(i) \/ KeychainBack(i)
    \/ UNCHANGED vars

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A w \in Writers : WF_vars(AcquireCredLock(w))
    /\ \A w \in Writers : WF_vars(VerifyPinned(w))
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

\* A chat's key changes only by the person's choice, and a chat sends only
\* under its own key's team (Send).
NoSilentMove == (\A c \in Chats : ckey[c] = chosen[c]) /\ ~teamSwitch

\* A chat that sent with the old record's login of one account never sends
\* with another account's, unless the person signed in in its process since
\* (Send, CommitChecks); a chat on an entry that names the old record never
\* sends another account's tokens than the one the team pick that filed it
\* knew or could learn (pickAcct); a turn's pick never takes a token of
\* another account than the turn's own token, and a turn whose token a pick
\* kept never takes one later, by a 401 renewal either (TurnPick,
\* TurnRenew); and the account the record says a new fx checked is
\* its tokens' own, so a chat that trusts it sends its own account's tokens.
NoSilentAccountSwitch ==
    /\ ~acctSwitch
    /\ legacy.chk \in {None, famAcct[legacy.fam]}

\* Witnesses, which must fail: a chat waits for the person to confirm their
\* account; a chat sends under its own team after an older fx moved the
\* record to another team of the same account.
NoAccountPause == paused = {}
NoKeptTeamSend == ~keptSend
\* Witnesses, which must fail: a turn's pick kept the turn's token, bound to
\* the process's account; a turn that started stopped (its pick stopped it,
\* or a renewal in the middle of it paused the chat). Old record families
\* start at 2, so a turn token's family 0 means no turn yet.
NoKeptTurnToken == \A c \in Chats : boundAcct[c] = None
NoTurnStop == \A c \in Chats : turn[c].on \/ turn[c].fam = 0

\* A chat whose key holds a working login is let send.
NoHeldChat == \A c \in Chats : LiveFor(ckey[c]) => Admitted(c)

\* A "login ended" line names the chat's own key.
EndedOnlyOwnKey == \A c \in Chats : cst[c] = "wait_ended" => endKey[c] = ckey[c]

OneLinePerProblem == \A c \in Chats : lines[c] <= 1

\* In "B" a key of a known account holds its own account's tokens, or a
\* login of no known account (a moved old record). A key on "L" holds what
\* old fx last wrote, of any account: its chats check the account before
\* they send (NoSilentAccountSwitch).
OwnLogin(k) ==
    \/ Design # "B"
    \/ AcctOf[k] = None
    \/ entry[k].cred = LegacyCred
    \/ famAcct[View(k).fam] \in {AcctOf[k], None}

NoLostLogin == \A k \in wanted : Visible(k) /\ OwnLogin(k)

NoSpentRefresh == ~reused

NoFalseEnded == ~falseEnded

\* In "B", no KeyMutation finishes AcquireCredLock + VerifyPinned holding a lock
\* on a credential that entry[op.k] no longer points to (planted bug SkipVerifyPinned).
NoStalePin == ~stalePin

\* In "B" a new fx reads and renews the old record in place, and takes it
\* away only by a person's sign-out of a key on it: the commit of a logout
\* op on "L" (CommitOldRef). A move takes it away too (planted bug
\* MoveLegacy).
OldRecordSignOut ==
    \E w \in Procs \cup {Shell} :
        /\ wop[w].kind = "logout"
        /\ wop[w].c = LegacyCred
        /\ wop'[w] = NoOp

OldLoginKept == [][Design = "B" /\ legacy.k # None /\ legacy'.k = None => OldRecordSignOut]_legacy

\* An isolated SSO grant (OwnIds, F-010) belongs to at most one listed key.
SsoGrantTargetsOne ==
    Design = "B" => \A j, k \in index :
        (entry[j].cred \in OwnIds /\ entry[j].cred = entry[k].cred) => j = k

\* While the login stays live, the chat goes on; a sign-out before the next
\* watch keeps it waiting, as it must. For grant-scoped SSO (F-010), an SSO
\* sign-in writes an isolated grant in OwnIds that reaches only the target team
\* (SsoGrantTargetsOne), while a plain non-SSO sign-in writes AcctOf[k] and
\* reaches every sibling team still pointing at that shared credential.
SignInReachesAll ==
    /\ []SsoGrantTargetsOne
    /\ \A c \in Chats : (cst[c] = "wait_ended" /\ LiveFor(ckey[c])) ~> (cst[c] = "run" \/ ~LiveFor(ckey[c]))

\* At the reset (Reset is fair: time passes) or by a switch, unless the login
\* ended or was signed out meanwhile, which shows the ended line instead.
LimitEnds == \A c \in Chats : (cst[c] = "wait_limit") ~> (cst[c] # "wait_limit" \/ ~Visible(ckey[c]))

====
