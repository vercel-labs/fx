---- MODULE SharedLogins ----
\* Several fx processes sharing one saved login for one MCP server
\* (src/core/mcp_host/runtime.zig pickUpLogin, refreshDue and saveCredential,
\* credentials.zig removeIfSame, put, remove and tryRefreshLock, and the
\* record of a dropped login, dropped_logins.zig).
\*
\* The store holds the version of the login last saved, 0 for none; each
\* sign-in or refresh anywhere is a new, higher version. Each process holds a
\* version in memory, 0 when signed out, and remembers the last saved version
\* it had or tried (`tried`, a digest in the code).
\*   - SignIn: a process signs in and saves its version. With SaveFaults the
\*     save may fail: it keeps using the version, the store keeps the login
\*     before, and it remembers no saved login as its own, since the one
\*     saved is not the one it holds (`saveSignedIn`). It remembers the one
\*     it had or tried before, or the one an earlier such sign-in replaced,
\*     as the one its sign-in replaced (`seen`,
\*     `Flags.replaced`): a refresh takes it as no newer login, and one that
\*     finds no saved login at all signs out, as when it had its own.
\*   - Refused: the server stops taking the version a process holds (a newer
\*     sign-in elsewhere replaced it, or it expired). Its tokens drop, it
\*     needs a login, and it removes the saved login only if that is its own.
\*   - NeedsScope: the server wants more than the version a process holds
\*     (a step-up); it needs a login but keeps its tokens, so nothing is
\*     removed and the saved login is still its own.
\*   - PickUp: a process that needs a login takes the saved one, unless it
\*     already had or tried it.
\*     One that still holds its own (a step-up) and finds no saved login
\*     at all signs out, as a refresh does (PickUpGone).
\*   - Logout: a sign-out on purpose removes the saved login, whoever saved
\*     it. Where the server takes revocations (Revocation) it revokes what the
\*     process holds, and the saved login too when it is not the one the
\*     process had or tried (`.logout`, `holds`, Engine.adoptCredential); elsewhere
\*     nothing ends at the server. The process holds and remembers nothing.
\*   - Refresh: the access token a process holds runs out. Each refresh token
\*     works once (WorkOS; RFC 9700 4.14.2): a refresh returns the next version
\*     and retires the one sent, and the server refuses a retired one sent
\*     again; with RevokeOnReplay that also stops every version of its chain.
\*     Under the login's refresh lock, so one process refreshes at a time, a
\*     process takes a newer saved login if there is one, and refreshes only
\*     if not. With no saved login at all where it had one, another process
\*     logged out: it signs out too, rather than saving its refresh back.
\*     With SaveFaults the save of what it got may fail: it keeps using it,
\*     and the saved login it had stays its own.
\*   - The record of a dropped login (`dropped`): a drop that removes the
\*     process's own saved login records why, in the same step, under the
\*     store's lock; a save (sign-in or refresh) and a logout clear it in
\*     theirs. Other processes and the next run read it to say why the server
\*     needs a login, so it must never outlive a login saved since
\*     (DroppedOnlyWhileNoLogin), nor follow a logout (LogoutLeavesNoRecord).
EXTENDS Naturals

CONSTANTS
    Procs,          \* fx processes sharing the store
    MaxVer,         \* sign-ins and refreshes per run
    RevokeOnReplay, \* a retired version sent again stops its whole chain
    SaveFaults,     \* a sign-in's or a refresh's save may fail
    Revocation      \* the server takes revocations

Vers == 1..MaxVer

VARIABLES
    store,    \* the saved version, 0 for none
    held,     \* [Procs -> the version held, 0 for none]
    tried,    \* [Procs -> the last saved version had or tried, 0 for none]
    seen,     \* [Procs -> the version it had or tried when its sign-in's save failed, 0 for none]
    needs,    \* [Procs -> needs a login]
    unsaved,  \* [Procs -> holds a version its save failed to keep]
    next,     \* the next version, by sign-in or refresh
    dead,     \* the versions the server no longer takes
    chain,    \* [Vers -> the sign-in each version descends from, 0 if unused]
    out,      \* the user logged out, and nobody signed in since
    outFor,   \* [Procs -> a logout removed a saved login p knew of, and nobody signed in since]
    dropped,  \* the store holds a record of why the last saved login was dropped
    \* Ghosts.
    erased,   \* a refusal removed a newer login another process saved
    retook,   \* a process took a version it had or tried before
    replayed, \* a process sent a retired version while a later one was saved
    stale,    \* a refusal left saved an older version the process had refreshed away
    resurrected, \* a refresh saved a login while the user's logout stood
    leftValid,   \* a logout left the saved login valid at a server that revokes
    known        \* [Procs -> the saved version p last had, tried, or replaced with a sign-in it
                 \* couldn't save, 0 for none]: what p could know is gone, apart from `tried` and `seen`

vars == <<store, held, tried, seen, needs, unsaved, next, dead, chain, out, outFor, dropped, erased, retook, replayed, stale, resurrected, leftValid, known>>
ghosts == <<erased, retook, replayed, stale, resurrected, leftValid>>

TypeOK ==
    /\ store \in 0..MaxVer
    /\ held \in [Procs -> 0..MaxVer]
    /\ tried \in [Procs -> 0..MaxVer]
    /\ seen \in [Procs -> 0..MaxVer]
    /\ needs \in [Procs -> BOOLEAN]
    /\ unsaved \in [Procs -> BOOLEAN]
    /\ next \in 1..(MaxVer + 1)
    /\ dead \subseteq Vers
    /\ chain \in [Vers -> 0..MaxVer]
    /\ out \in BOOLEAN
    /\ outFor \in [Procs -> BOOLEAN]
    /\ dropped \in BOOLEAN
    /\ erased \in BOOLEAN /\ retook \in BOOLEAN /\ replayed \in BOOLEAN /\ stale \in BOOLEAN
    /\ resurrected \in BOOLEAN /\ leftValid \in BOOLEAN
    /\ known \in [Procs -> 0..MaxVer]

Init ==
    /\ store = 0
    /\ held = [p \in Procs |-> 0]
    /\ tried = [p \in Procs |-> 0]
    /\ seen = [p \in Procs |-> 0]
    /\ needs = [p \in Procs |-> FALSE]
    /\ unsaved = [p \in Procs |-> FALSE]
    /\ next = 1
    /\ dead = {}
    /\ chain = [v \in Vers |-> 0]
    /\ out = FALSE
    /\ outFor = [p \in Procs |-> FALSE]
    /\ dropped = FALSE
    /\ erased = FALSE /\ retook = FALSE /\ replayed = FALSE /\ stale = FALSE
    /\ resurrected = FALSE /\ leftValid = FALSE
    /\ known = [p \in Procs |-> 0]

SignIn(p) ==
    /\ next <= MaxVer
    /\ held' = [held EXCEPT ![p] = next]
    /\ needs' = [needs EXCEPT ![p] = FALSE]
    /\ next' = next + 1
    /\ chain' = [chain EXCEPT ![next] = next]
    /\ out' = FALSE
    /\ outFor' = [q \in Procs |-> FALSE]
    /\ \/ /\ store' = next
          /\ tried' = [tried EXCEPT ![p] = next]
          /\ seen' = [seen EXCEPT ![p] = 0]
          /\ unsaved' = [unsaved EXCEPT ![p] = FALSE]
          /\ dropped' = FALSE   \* put clears the record of the login before
          /\ known' = [known EXCEPT ![p] = next]
       \/ /\ SaveFaults
          \* The save fails: the login saved before is not the one p holds.
          /\ tried' = [tried EXCEPT ![p] = 0]
          \* A second failed save keeps the one the first replaced.
          /\ seen' = [seen EXCEPT ![p] = IF tried[p] # 0 THEN tried[p] ELSE seen[p]]
          /\ unsaved' = [unsaved EXCEPT ![p] = TRUE]
          /\ UNCHANGED <<store, dropped, known>>
    /\ UNCHANGED <<dead, erased, retook, replayed, stale, resurrected, leftValid>>

\* p's tokens drop and it needs a login; it removes the saved login only if
\* that is its own.
Drop(p) ==
    /\ held' = [held EXCEPT ![p] = 0]
    /\ needs' = [needs EXCEPT ![p] = TRUE]
    /\ unsaved' = [unsaved EXCEPT ![p] = FALSE]
    /\ store' = IF store = tried[p] THEN 0 ELSE store
    \* removeIfSame records why only when it removed p's own saved login; a
    \* login gone already, as after a logout, records nothing.
    /\ dropped' = (dropped \/ (store # 0 /\ store = tried[p]))
    /\ erased' = (erased \/ (store > tried[p] /\ store' = 0))
    /\ stale' = (stale \/ (store' # 0 /\ store' < held[p] /\ store' \in dead /\ chain[store'] = chain[held[p]]))

Refused(p) ==
    /\ held[p] # 0
    /\ dead' = dead \cup {held[p]}
    /\ Drop(p)
    /\ UNCHANGED <<tried, seen, next, chain, out, outFor, retook, replayed, resurrected, leftValid, known>>

NeedsScope(p) ==
    /\ held[p] # 0
    /\ ~needs[p]
    /\ needs' = [needs EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<store, held, tried, seen, unsaved, next, dead, chain, out, outFor, dropped, known>>
    /\ UNCHANGED ghosts

PickUp(p) ==
    /\ needs[p]
    /\ store # 0
    /\ store # tried[p]
    /\ store # seen[p]
    /\ held' = [held EXCEPT ![p] = store]
    /\ tried' = [tried EXCEPT ![p] = store]
    /\ needs' = [needs EXCEPT ![p] = FALSE]
    /\ unsaved' = [unsaved EXCEPT ![p] = FALSE]
    \* A version p had, tried, or replaced is no login to take again.
    /\ retook' = (retook \/ store = tried[p] \/ store = known[p])
    /\ known' = [known EXCEPT ![p] = store]
    /\ UNCHANGED <<store, seen, next, dead, chain, out, outFor, dropped, erased, replayed, stale, resurrected, leftValid>>

Logout(p) ==
    /\ held' = [held EXCEPT ![p] = 0]
    /\ tried' = [tried EXCEPT ![p] = 0]
    /\ seen' = [seen EXCEPT ![p] = 0]
    /\ needs' = [needs EXCEPT ![p] = TRUE]
    /\ unsaved' = [unsaved EXCEPT ![p] = FALSE]
    /\ store' = 0
    \* A logout that removed no saved login ends no login another process saves.
    /\ out' = (out \/ store # 0)
    \* A process knows the saved login is gone if it had or tried one, or its failed sign-in replaced one;
    \* a logout that removed nothing ends nothing it could tell (`tryRefresh`).
    /\ outFor' = [q \in Procs |-> outFor[q] \/ (store # 0 /\ known[q] # 0)]
    /\ known' = [known EXCEPT ![p] = 0]
    /\ dropped' = FALSE   \* remove clears the record too
    \* The saved login goes too unless p takes it for its own (`holds`).
    /\ dead' = IF Revocation THEN dead \cup ({held[p]} \ {0}) \cup (IF store # 0 /\ store # tried[p] THEN {store} ELSE {}) ELSE dead
    /\ leftValid' = (leftValid \/ (Revocation /\ store # 0 /\ store \notin dead'))
    /\ UNCHANGED <<next, chain, erased, retook, replayed, stale, resurrected>>

\* Another process saved a login this one hasn't had or tried.
Newer(p) == store # 0 /\ store # tried[p] /\ store # seen[p]

\* p takes the newer saved login in place of refreshing its own.
Take(p) ==
    /\ held' = [held EXCEPT ![p] = store]
    /\ tried' = [tried EXCEPT ![p] = store]
    /\ unsaved' = [unsaved EXCEPT ![p] = FALSE]
    /\ retook' = (retook \/ store = tried[p] \/ store = known[p])
    /\ known' = [known EXCEPT ![p] = store]
    /\ UNCHANGED <<store, seen, needs, next, dead, chain, out, outFor, dropped, erased, replayed, stale, resurrected, leftValid>>

\* The saved login is a later version of v's chain, so sending v was avoidable.
SavedLater(v) == store # 0 /\ chain[store] = chain[v] /\ store > v

\* p sends the version it holds. A working one is retired for the next
\* version, which is saved, or with SaveFaults may fail to be: then the store
\* keeps what it had and p's `tried` stays. A retired one is refused.
Send(p) ==
    LET v == held[p] IN
    IF v \notin dead
    THEN /\ next <= MaxVer
         /\ held' = [held EXCEPT ![p] = next]
         /\ dead' = dead \cup {v}
         /\ chain' = [chain EXCEPT ![next] = chain[v]]
         /\ next' = next + 1
         /\ \/ /\ store' = next
               /\ tried' = [tried EXCEPT ![p] = next]
               /\ unsaved' = [unsaved EXCEPT ![p] = FALSE]
               /\ resurrected' = (resurrected \/ outFor[p])
               \* A login saved that no logout removed is a new saved login, as a sign-in's is.
               /\ out' = (out /\ outFor[p])
               /\ outFor' = IF outFor[p] THEN outFor ELSE [q \in Procs |-> FALSE]
               /\ known' = [known EXCEPT ![p] = next]
               /\ dropped' = FALSE
            \/ /\ SaveFaults
               /\ unsaved' = [unsaved EXCEPT ![p] = TRUE]
               /\ UNCHANGED <<store, tried, out, outFor, resurrected, dropped, known>>
         /\ UNCHANGED <<seen, needs, erased, retook, replayed, stale, leftValid>>
    ELSE /\ replayed' = (replayed \/ SavedLater(v))
         /\ dead' = IF RevokeOnReplay THEN dead \cup {w \in Vers : chain[w] = chain[v]} ELSE dead
         /\ Drop(p)
         /\ UNCHANGED <<tried, seen, next, chain, out, outFor, retook, resurrected, leftValid, known>>

\* No saved login where p had one: another process logged out of it, or
\* removed the server.
EndedElsewhere(p) == store = 0 /\ (tried[p] # 0 \/ seen[p] # 0)

\* p signs out too: it revokes what it holds where the server takes
\* revocations, and saves nothing (`tryRefresh`).
SignOutToo(p) ==
    /\ held' = [held EXCEPT ![p] = 0]
    /\ tried' = [tried EXCEPT ![p] = 0]
    /\ seen' = [seen EXCEPT ![p] = 0]
    /\ needs' = [needs EXCEPT ![p] = TRUE]
    /\ unsaved' = [unsaved EXCEPT ![p] = FALSE]
    /\ dead' = IF Revocation THEN dead \cup {held[p]} ELSE dead
    /\ known' = [known EXCEPT ![p] = 0]
    /\ UNCHANGED <<store, next, chain, out, outFor, dropped>>
    /\ UNCHANGED ghosts

\* p needs a login but still holds its own, after a step-up, and no login is
\* saved where it had one: another process logged out of it or dropped it. p
\* signs out too, as Refresh does (`pickUpLogin`, `lostHeldLogin`).
PickUpGone(p) ==
    /\ needs[p]
    /\ held[p] # 0
    /\ EndedElsewhere(p)
    /\ SignOutToo(p)

\* Under the login's refresh lock: a newer saved login if there is one; none
\* where p had one, and p signs out; else a refresh.
Refresh(p) ==
    /\ held[p] # 0 /\ ~needs[p]
    /\ IF Newer(p) THEN Take(p)
       ELSE IF EndedElsewhere(p) THEN SignOutToo(p)
       ELSE Send(p)

\* Nothing happens: a run may end anywhere, so no state is a deadlock.
Idle == UNCHANGED vars

Next ==
    \/ \E p \in Procs :
        SignIn(p) \/ Refused(p) \/ NeedsScope(p) \/ PickUp(p) \/ PickUpGone(p) \/ Logout(p) \/ Refresh(p)
    \/ Idle

Spec == Init /\ [][Next]_vars

\* A refusal never removes a newer login another process saved.
NoNewerLoginErased == ~erased

\* A process never takes a version it had or tried before.
NoLoginRetaken == ~retook

\* What a process holds is the version it last had or tried, unless it
\* couldn't save it; so a refused process removes its own saved login, and
\* only that.
HeldIsTried == \A p \in Procs : held[p] # 0 /\ ~unsaved[p] => held[p] = tried[p]

\* A process never sends a refresh token that a refresh saved in the store
\* has retired.
NoRetiredRefresh == ~replayed

\* A refused process never leaves saved a version it had refreshed away, so
\* nothing takes that one later.
NoStaleLoginLeft == ~stale

\* Once the user logs out of a saved login a process knew of, no refresh of
\* that process saves a login again until someone signs in.
LogoutStays == ~resurrected

\* A logout leaves no saved login valid at a server that takes revocations.
LogoutRevokesSaved == ~leftValid

\* The record of why a login was dropped exists only while no login is saved,
\* so no surface says a saved login is gone.
DroppedOnlyWhileNoLogin == dropped => store = 0

\* A logout is a logout: no refused refresh of a login it removed records a
\* drop, until someone signs in again (`credentials.zig` removeIfSame).
LogoutLeavesNoRecord == out => ~dropped
====
