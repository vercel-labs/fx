---- MODULE SignIn ----
\* fx's MCP sign-in for one HTTP server (vercel-labs/fx at 53a561bea).
\*
\* Code:
\*   - src/core/mcp_host/runtime.zig: startLogin (a login already under way
\*     for the server is the one asked for: its address is shown again;
\*     else a new Login: a loopback listener and the awaitBrowser task, then
\*     engine.signIn, which starts a flow only when none is running,
\*     client.zig Auth.signIn), awaitBrowser (the first
\*     `GET /callback`, or for a bridged server the first form posted from
\*     the bridge's origin, carrying the state `.authorize` gave the
\*     listener, closes the listener and is posted as finish_login; the task
\*     then ends),
\*     finishLogin (`fx mcp login NAME --no-browser`: a pasted address,
\*     past the listener), `.finish_login` (engine.finishSignIn: the engine's
\*     flow checks the state),
\*     onServer `.authorize` / `.signed_in` / `.sign_in_failed`, expireLogins
\*     (5 minutes), shutdown (endLogin for every login, each with a
\*     `.sign_in_failed`: the MCP config changed). While another
\*     host is retired but alive, a login waits.
\*   - src/core/mcp_host/runtime.zig, the check request (CheckFirst): `.signed_in`
\*     (the engine holds the new tokens, unsaved) marks the login confirming
\*     and sends engine.reconnect; Confirm is concludeSignIn, called by the
\*     server's answer: `.tools` ok (accept), `.auth_required` that isn't a
\*     step-up (refuse: discardLogin, nothing saved, `.sign_in_failed`),
\*     `.tools` not ok, `.failed`, or `.phase` backoff or failed (fail: saved,
\*     `.signed_in_unchecked`), or expireLogins after 45 s (`checkFailed`: refused when the
\*     engine holds a 401 for the token, else fail; ExpireCheck). A 401 to the check
\*     request starts a refresh. When that refresh gets no usable answer (a 5xx, a 429,
\*     no answer in time) the engine ends the request as `.failed` (`auth_unavailable`),
\*     which also moves the server to `.phase` backoff, or as a `.tools` that is not ok,
\*     but it still holds the 401 (`Engine.loginRejected`): whichever of these the host
\*     sees first, `checkFailed` takes it as a refusal too (refuse_unrenewed). A `.credential`
\*     meanwhile is held. PickUp is pickUpLogin in another fx process.
\*   - src/core/mcp_host/runtime.zig, the read again for an unreadable store:
\*     the server's `Flags.unread` (restoreCredentials, adoptSaved) is StoreUnreadable;
\*     pickUpLogin (takeSaved clears it on a read of that server's login that works) is
\*     Reread, and skips a server with a login under way; the `.auth_required` handler
\*     answers a sign-in's check request (concludeSignIn) before its unread branch
\*     (UnreadFirst FALSE). The model has one server, so a marker per server is the
\*     host's one marker here.
\*   - src/core/mcp_host/login.zig: Listener.accept, takeReturn, takeForm
\*     (any other return gets a 404 and the wait goes on; the return it takes
\*     closes the listener, so a fixed `callback_port` is free for the next
\*     sign-in while this one redeems its code and checks its token: Took).
\*   - src/core/app/app_mcp_runtime.zig HostSink: `.authorize` sets the
\*     shell's "Signing in to NAME" (sign_in), `.signed_in` and
\*     `.sign_in_failed` clear it; it lives in the shell's State, not in the
\*     host, so it outlives a host a reload replaces. reloadHost reloads the
\*     host in place (Runtime.reload): a change that leaves the server alone
\*     leaves its login, and one that removes or changes it ends the login
\*     (dropServer: endLogin with a `.sign_in_failed`). It replaces the host
\*     only when the loader can't reload in place (the config went empty or
\*     came back, or the reload failed); the old one goes with its last lease.
\*   - src/mcp/auth/client.zig finishSignIn + core/auth.zig: a response whose
\*     state isn't the live flow's fails the sign-in; the code is redeemed
\*     only when it matches.
\*
\* A new login is confirmed before it is kept and reported (CheckFirst, the fix):
\* the token exchange only gives the engine a token, which stays in memory. The
\* host sends one request with it (the connect and tools/list `fx mcp show`
\* uses) and the server's answer ends the sign-in:
\*   - accepted: the login is saved, then "Signed in to NAME." (`.signed_in`);
\*   - refused (a 401, whether or not the refresh it starts then works):
\*     `.sign_in_failed` with the server's error, and the token is never saved;
\*   - no answer in time, a 5xx, a dropped connection, or a 403 that isn't a step-up
\*     (the server answered, but not about the token): that is a check that
\*     failed, not a refusal. The login is saved, and "Signed in to NAME" says fx
\*     couldn't check the login with it.
\* Before the fix (CheckFirst FALSE) the exchange saved and reported at once.
\* The server's answer to a request with login k's token is `srv`, fixed when
\* the run starts. Another fx process takes any login that is saved
\* (pickUpLogin in runtime.zig; SharedLogins.tla), so a refused token that was
\* ever saved can be taken.
\*
\* A login that ends in failure leaves an event in the process's sign-in log
\* (src/core/mcp_host/sign_in_events.zig), read by `/trace` whether or not FX_TRACE is
\* on. `events` is what the log holds for each login: each action that
\* ends a login in failure adds its event, in the same step that sends its `.sign_in_failed`
\* notice, and FailureLeavesEvent says none ended without one. The log belongs to the
\* process, not the host, so a host's end (Release, Replace) records the failures it causes too.
\*
\* A login has one end, its first. When the host ends it itself (the browser's deadline, a
\* logout, a reload that drops its server, the host's end), that cancels the engine's flow,
\* and the engine then reports the flow as cancelled: LateFailure. The host finds no login
\* under way and records and says nothing, so OneEndOneEvent and ProblemNamesTheEnd hold:
\* `/trace` names the host's reason, not the engine's `cancelled`. Recording it was the bug
\* the live run found: two events for the browser's deadline, the second `cancelled`.
\*
\* Logins are numbered 1..MaxLogins in the order started; login k's flow has
\* its own state, also k. A callback carries a state: 0 is one fx never made.
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    MaxLogins,  \* logins started
    MaxHosts,   \* hosts (one per reload)
    MaxLeases,  \* leases one host holds at once
    Bridge,     \* the server signs in through a bridge page (Slack through fx.sh)
    CheckFirst  \* a new login is confirmed by the server before it is kept and reported

Logins == 1..MaxLogins
\* The order of two branches of the host's `.auth_required` handler. fx has the
\* sign-in's own answer first: a 401 to the request that checks a new login ends
\* that sign-in (concludeSignIn). With UnreadFirst, the branch added for an
\* unreadable store (read the store again, else say it can't be read)
\* would take that 401 and swallow it. A findings config sets it to TRUE.
UnreadFirst == FALSE
UnreadFirstYes == TRUE
Hosts == 1..MaxHosts
States == 0..MaxLogins
\* What reaches a listener: the browser's GET /callback, a bridge page's
\* form from the bridge's origin, a form from any other origin, or an
\* unrelated request (an icon).
Kinds == {"get", "form_ours", "form_foreign", "other"}
Phases == {"unused", "open", "consumed", "redeeming", "confirming", "closed"}
\* What the server answers a request with a login's token: accepts it, refuses
\* it (401), refuses it and then the refresh the 401 starts gets no usable answer
\* (refuse_unrenewed), or fails (a 5xx, a dropped connection, no answer in time,
\* a 403 that isn't a step-up).
Answers == {"accept", "refuse", "fail", "refuse_unrenewed"}
\* Restricts ck[1].srv in Init so SignIn.stress can be checked in four disjoint
\* parts (one per value of Answers). Proof: no action in Next changes ck[k].srv
\* (every ck' update only changes .notified, .asked, or .taken), so ck[1].srv is
\* constant along every behavior and the four parts partition both the reachable
\* states and the behavior set with no overlap. Leaving FirstAnswers as Answers
\* keeps every existing config unchanged.
FirstAnswers == Answers
FirstAccept == {"accept"}
FirstRefuse == {"refuse"}
FirstFail == {"fail"}
FirstRefuseUnrenewed == {"refuse_unrenewed"}
\* The answers that refuse the token. The 401 stands whatever the refresh does after it.
Refusals == {"refuse", "refuse_unrenewed"}
\* The host's reading of a 401 whose refresh got no usable answer. fx has it as a
\* refusal (`Runtime.checkFailed` asks the engine for the 401 it holds). With
\* RefreshFailAsUnchecked the host would read the failed refresh as a check that
\* couldn't be made, as fx did before: a findings config sets it to TRUE.
RefreshFailAsUnchecked == FALSE
RefreshFailAsUncheckedYes == TRUE
\* The host's reading of the 45 second wait for the check request when the engine holds a 401 for
\* the token (a refresh or a retry that 401 started is still pending). fx has it as a refusal
\* (`checkFailed`, as for every other failed check). With DeadlineKeepsRefused the deadline would
\* keep the login with a note, as fx did before: a planted bug sets it to TRUE.
DeadlineKeepsRefused == FALSE
DeadlineKeepsRefusedYes == TRUE
\* Whether the listener closes once it takes its sign-in's return. fx closes it there
\* (Listener.accept). Without it, as fx did before, the port listened until the login
\* ended: a planted bug sets it to FALSE.
CloseOnReturn == TRUE

VARIABLES
    cur, alive, retired, leases,
    phase,      \* [Logins -> Phases]: open = the listener accepts; consumed = its
                \* task took a callback the owner hasn't handled
    hostOf,     \* [Logins -> 0..MaxHosts]
    got,        \* [Logins -> States]: the state its callback carried
    live,       \* [Hosts -> 0..MaxLogins]: the host's login (runtime.logins)
    flow,       \* [Hosts -> States]: the engine's live flow there (0: none)
    shownUrl,   \* [Logins -> BOOLEAN]: its `.authorize` notice came
    indicator,  \* the shell says "Signing in to NAME"
    saved,      \* the logins kept in the store
    ck,         \* [Logins -> [srv, notified, asked, taken]]: srv is the server's answer to a
                \* request with that login's token; notified: `.signed_in` was sent;
                \* asked: that request got its answer; taken: another fx took the saved login
    next,       \* the next login's number
    unread,     \* the server's `Flags.unread`: its saved login couldn't be read, at the start or
                \* when a reload added it; a read of it that works clears it
    swapped,    \* ghost: the host took a saved login in place of the one a sign-in holds
    gone,       \* the logins a logout cut off while they waited for their check request
    badRedeem,      \* ghost: a code was redeemed for a state not the live flow's
    foreignTaken,   \* ghost: a listener took what its kind of sign-in must refuse
    events,         \* ghost: [Logins -> EventLists], the events the sign-in log holds for each login
    taken           \* [Logins -> BOOLEAN]: its listener took the browser's return (Took), until
                    \* the login ends (KeepTaken)

vars == <<cur, alive, retired, leases, phase, hostOf, got, live, flow, shownUrl, indicator, saved, ck, next, badRedeem, foreignTaken, unread, swapped, gone, events, taken>>

\* The log with the end event of login k added.
Recorded(ev, k) == [ev EXCEPT ![k] = Append(@, "end")]
\* What the log may hold for a login: nothing, its end, and (a bug) the end and an event of the engine's late failure.
EventLists == UNION {[1..n -> {"end", "late"}] : n \in 0..2}

Open(k) == phase[k] \in {"open", "consumed", "redeeming"}
\* A login under way, its check request included: the host keeps it, and the
\* shell its "Signing in", until the server answers.
Pending(k) == Open(k) \/ phase[k] = "confirming"
\* Its loopback port takes connections: from StartLogin until the login ends, or
\* until the listener takes the browser's return. After a pasted address the
\* listener still waits, until the login ends.
Listening(k) == Pending(k) /\ ~(CloseOnReturn /\ taken[k])

TypeOK ==
    /\ cur \in Hosts /\ alive \in [Hosts -> BOOLEAN] /\ retired \in [Hosts -> BOOLEAN]
    /\ leases \in [Hosts -> 0..MaxLeases]
    /\ phase \in [Logins -> Phases]
    /\ hostOf \in [Logins -> 0..MaxHosts]
    /\ got \in [Logins -> States]
    /\ live \in [Hosts -> 0..MaxLogins]
    /\ flow \in [Hosts -> States]
    /\ shownUrl \in [Logins -> BOOLEAN]
    /\ indicator \in BOOLEAN /\ saved \subseteq Logins
    /\ ck \in [Logins -> [srv : Answers, notified : BOOLEAN, asked : BOOLEAN, taken : BOOLEAN]]
    /\ next \in 1..(MaxLogins + 1)
    /\ badRedeem \in BOOLEAN /\ foreignTaken \in BOOLEAN
    /\ unread \in BOOLEAN /\ swapped \in BOOLEAN /\ gone \subseteq Logins
    /\ events \in [Logins -> EventLists]
    /\ taken \in [Logins -> BOOLEAN]

Init ==
    /\ cur = 1 /\ alive = [h \in Hosts |-> h = 1] /\ retired = [h \in Hosts |-> FALSE]
    /\ leases = [h \in Hosts |-> 0]
    /\ phase = [k \in Logins |-> "unused"]
    /\ hostOf = [k \in Logins |-> 0]
    /\ got = [k \in Logins |-> 0]
    /\ live = [h \in Hosts |-> 0]
    /\ flow = [h \in Hosts |-> 0]
    /\ shownUrl = [k \in Logins |-> FALSE]
    /\ indicator = FALSE /\ saved = {}
    /\ ck \in [Logins -> [srv : Answers, notified : {FALSE}, asked : {FALSE}, taken : {FALSE}]]
    /\ ck[1].srv \in FirstAnswers
    /\ next = 1
    /\ badRedeem = FALSE /\ foreignTaken = FALSE
    /\ unread = FALSE /\ swapped = FALSE /\ gone = {} /\ events = [k \in Logins |-> <<>>]
    /\ taken = [k \in Logins |-> FALSE]

\* endLogin(k): cancel its task, close its listener, forget it. No notice.
Ended(k) == [phase EXCEPT ![k] = "closed"]

\* The host's login, while it's under way.
SigningIn(h) == live[h] # 0 /\ Pending(live[h])

\* `/mcp login NAME` or `fx mcp login NAME` on the current host, or the same
\* login `add` starts for a new server that asks for one (verbs.zig
\* signInAfterAdd, app_mcp_runtime.zig signInAfterAdd). It waits while any
\* other host is alive. The engine starts a flow only when none is running.
StartLogin ==
    /\ alive[cur] /\ next <= MaxLogins
    /\ \A h \in Hosts : alive[h] => h = cur
    /\ ~SigningIn(cur)
    /\ LET k == next
       IN /\ phase' = [phase EXCEPT ![k] = "open"]
          /\ hostOf' = [hostOf EXCEPT ![k] = cur]
          /\ live' = [live EXCEPT ![cur] = k]
          /\ flow' = IF flow[cur] = 0 THEN [flow EXCEPT ![cur] = k] ELSE flow
          /\ next' = next + 1
    /\ UNCHANGED <<cur, alive, retired, leases, got, shownUrl, indicator, saved, ck, badRedeem, foreignTaken, unread, swapped, gone, events>>

\* The same, asked for while the host's login is under way: that login is
\* the one asked for, and its listener and flow stay. Its address, if it
\* came, is shown again.
AgainLogin ==
    /\ alive[cur]
    /\ \A h \in Hosts : alive[h] => h = cur
    /\ SigningIn(cur)
    /\ UNCHANGED vars

\* The engine's `.authorize` event for login k: the notice sets the shell's
\* "Signing in" and carries the URL (with the state and redirect port).
Authorize(k) ==
    /\ phase[k] = "open" /\ alive[hostOf[k]] /\ live[hostOf[k]] = k /\ ~shownUrl[k]
    /\ shownUrl' = [shownUrl EXCEPT ![k] = TRUE]
    /\ indicator' = TRUE
    /\ UNCHANGED <<cur, alive, retired, leases, phase, hostOf, got, live, flow, saved, ck, next, badRedeem, foreignTaken, unread, swapped, gone, events>>

\* login.zig takeReturn/takeForm: what the listener takes. A non-bridged
\* listener takes GET /callback; a bridged one takes a form only from the
\* bridge's origin. Either carries the login's own state. Anything else gets
\* a 404 and the wait goes on, so a stray return never ends a sign-in.
Takes(kind) == IF Bridge THEN kind = "form_ours" ELSE kind = "get"

Arrive(k, s, kind) ==
    /\ phase[k] = "open"
    /\ IF Takes(kind) /\ s = k
       THEN /\ phase' = [phase EXCEPT ![k] = "consumed"]
            /\ got' = [got EXCEPT ![k] = s]
            /\ foreignTaken' = (foreignTaken \/ kind \in {"form_foreign", "other"} \/ s # k)
       ELSE UNCHANGED <<phase, got, foreignTaken, unread, swapped, gone, events>>
    /\ UNCHANGED <<cur, alive, retired, leases, hostOf, live, flow, shownUrl, indicator, saved, ck, next, badRedeem, unread, swapped, gone, events>>

\* Arrive, with what the listener did: the return it took (phase consumed) ends
\* its wait, and the listener closes.
Took(k, s, kind) ==
    /\ Arrive(k, s, kind)
    /\ taken' = [taken EXCEPT ![k] = @ \/ phase'[k] = "consumed"]

\* Every other step keeps `taken`, but for a login it ends: its listener is
\* closed either way, so the model need not tell the two apart.
KeepTaken == taken' = [j \in Logins |-> taken[j] /\ phase'[j] # "closed"]

\* finishLogin: the address the browser ended on, pasted. It goes to the engine
\* as it is, past the listener, so a wrong one fails the sign-in there.
Paste(k, s) ==
    /\ phase[k] = "open"
    /\ phase' = [phase EXCEPT ![k] = "consumed"]
    /\ got' = [got EXCEPT ![k] = s]
    /\ UNCHANGED <<cur, alive, retired, leases, hostOf, live, flow, shownUrl, indicator, saved, ck, next, badRedeem, foreignTaken, unread, swapped, gone, events>>

\* `.finish_login`: the engine checks the state against the live flow.
Handle(k) ==
    /\ phase[k] = "consumed" /\ alive[hostOf[k]] /\ live[hostOf[k]] = k
    /\ LET h == hostOf[k]
           ok == flow[h] # 0 /\ got[k] = flow[h]
       IN IF ok
          THEN /\ phase' = [phase EXCEPT ![k] = "redeeming"]
               /\ badRedeem' = (badRedeem \/ got[k] # flow[h])
               /\ UNCHANGED <<live, flow, indicator, unread, swapped, gone, events>>
          ELSE \* `.sign_in_failed`: endLogin, then the notice clears the line.
               /\ phase' = Ended(k)
               /\ live' = [live EXCEPT ![h] = 0]
               /\ flow' = [flow EXCEPT ![h] = 0]
               /\ indicator' = FALSE
               /\ events' = Recorded(events, k)
               /\ UNCHANGED badRedeem
    /\ UNCHANGED <<cur, alive, retired, leases, hostOf, got, shownUrl, saved, ck, next, foreignTaken, unread, swapped, gone>>

\* The token endpoint answers the redemption. Failing: `.sign_in_failed`. A
\* token, with CheckFirst: the engine holds it and the host sends its check
\* request (Confirm); the login stays, with the shell's "Signing in". Without
\* CheckFirst (fx before the fix): the token is saved (a `credential` event)
\* and `.signed_in` is sent at once.
Redeemed(k, ok) ==
    /\ phase[k] = "redeeming" /\ alive[hostOf[k]]
    /\ LET h == hostOf[k]
       IN /\ flow' = [flow EXCEPT ![h] = 0]
          /\ IF ok /\ CheckFirst
             THEN /\ phase' = [phase EXCEPT ![k] = "confirming"]
                  /\ UNCHANGED <<live, indicator, saved, ck, unread, swapped, gone, events>>
             ELSE /\ phase' = Ended(k)
                  /\ live' = [live EXCEPT ![h] = 0]
                  /\ indicator' = FALSE
                  /\ events' = IF ok THEN events ELSE Recorded(events, k)
                  /\ saved' = IF ok THEN saved \cup {k} ELSE saved
                  /\ ck' = IF ok THEN [ck EXCEPT ![k].notified = TRUE] ELSE ck
    /\ UNCHANGED <<cur, alive, retired, leases, hostOf, got, shownUrl, next, badRedeem, foreignTaken, unread, swapped, gone>>

\* The server answers the check request with the new login's token (runtime.zig
\* `.signed_in`, once the engine's request with it ended). An accepted or an
\* unanswered one keeps the login, then reports it; a refused one, with or without
\* a failed refresh after it, reports the refusal (`.sign_in_failed`) and the token
\* goes with the login: it is never saved.
Confirm(k) ==
    /\ phase[k] = "confirming" /\ alive[hostOf[k]]
    /\ LET h == hostOf[k]
           \* What the host acts on: a refusal the unreadable-store branch swallowed is
           \* no answer, and the sign-in ends by its timeout (a login kept, with a note).
           a == IF UnreadFirst /\ unread /\ ck[k].srv \in Refusals THEN "fail"
                ELSE IF RefreshFailAsUnchecked /\ ck[k].srv = "refuse_unrenewed" THEN "fail"
                ELSE ck[k].srv
       IN /\ phase' = Ended(k)
          /\ live' = [live EXCEPT ![h] = 0]
          /\ indicator' = FALSE
          /\ saved' = IF a \notin Refusals THEN saved \cup {k} ELSE saved
          /\ events' = IF a \in Refusals THEN Recorded(events, k) ELSE events
          /\ ck' = [ck EXCEPT ![k].asked = TRUE, ![k].notified = (a \notin Refusals)]
    /\ UNCHANGED <<cur, alive, retired, leases, hostOf, got, flow, shownUrl, next, badRedeem, foreignTaken, unread, swapped, gone>>

\* expireLogins, 45 seconds after the check request went out, for a login that still waits for its
\* check: the owner doesn't wait longer. The engine's own timeouts end the request first unless a
\* refresh or a retry that a 401 started is still pending. A token the server refuses has had its 401
\* heard by then, so the login is refused and never saved, whatever the pending request would answer
\* (`checkFailed`). With no 401 held, the check failed: the login is kept, with a note.
\*
\* The model takes `srv` as already heard: a server that will refuse has sent its 401 before the
\* deadline. A server with a `startup_timeout_ms` over 45 seconds can send it later. fx then holds
\* no 401 at the deadline, so it keeps the login with the note, as in the case above. The late 401
\* reaches the host after the sign-in has ended, so it refuses a saved login (the server shows as
\* needing a login, with "refused the saved login"), not a new one. The login was saved before
\* that 401, so RefusedNeverSaved does not hold for it. The model leaves this case out: it has no
\* event for a 401 that comes after the sign-in ended.
ExpireCheck(k) ==
    /\ phase[k] = "confirming" /\ alive[hostOf[k]] /\ live[hostOf[k]] = k
    /\ LET h == hostOf[k]
           refused == ck[k].srv \in Refusals /\ ~DeadlineKeepsRefused
       IN /\ phase' = Ended(k)
          /\ live' = [live EXCEPT ![h] = 0]
          /\ indicator' = FALSE
          /\ saved' = IF ~refused THEN saved \cup {k} ELSE saved
          /\ events' = IF refused THEN Recorded(events, k) ELSE events
          /\ ck' = [ck EXCEPT ![k].asked = TRUE, ![k].notified = ~refused]
    /\ UNCHANGED <<cur, alive, retired, leases, hostOf, got, flow, shownUrl, next, badRedeem, foreignTaken, unread, swapped, gone>>

\* Another fx process takes a login that is saved (pickUpLogin).
PickUp(k) ==
    /\ k \in saved /\ ~ck[k].taken
    /\ ck' = [ck EXCEPT ![k].taken = TRUE]
    /\ UNCHANGED <<cur, alive, retired, leases, phase, hostOf, got, live, flow, shownUrl, indicator, saved, next, badRedeem, foreignTaken, unread, swapped, gone, events>>

\* The host's read of the server's saved login failed (restoreCredentials at the
\* start, adoptSaved for a server a reload added): `Flags.unread`.
StoreUnreadable ==
    /\ alive[cur] /\ ~unread
    /\ unread' = TRUE
    /\ UNCHANGED <<cur, alive, retired, leases, phase, hostOf, got, live, flow, shownUrl, indicator, saved, ck, next, badRedeem, foreignTaken, swapped, gone, events>>

\* The host reads the store again and takes a saved login (pickUpLogin, from the
\* `.auth_required` branch for an unreadable store, a tool request, a call, or a
\* status). A server with a login under way is skipped (`loginFor(i) != null`): what
\* the engine holds for a sign-in is never replaced by a saved login.
Reread ==
    /\ alive[cur] /\ ~SigningIn(cur)
    /\ unread' \in {unread, FALSE}
    /\ swapped' = (swapped \/ SigningIn(cur))
    /\ UNCHANGED <<cur, alive, retired, leases, phase, hostOf, got, live, flow, shownUrl, indicator, saved, ck, next, badRedeem, foreignTaken, gone, events>>

\* `/mcp logout NAME` (this is about the login, not how the revocation went): the
\* engine's tokens are signed out and revoked, and a login that waits for its check request goes
\* with them: runtime.zig `.logout` ends it (endLogin) with a `.sign_in_failed` notice, so the
\* check's answer has nothing to save and no \"Signed in\" follows. A login still waiting for its
\* browser is left as it is.
Logout ==
    /\ alive[cur]
    /\ IF SigningIn(cur) /\ phase[live[cur]] = "confirming"
       THEN /\ gone' = gone \cup {live[cur]}
            /\ phase' = Ended(live[cur])
            /\ live' = [live EXCEPT ![cur] = 0]
            /\ indicator' = FALSE
            /\ events' = Recorded(events, live[cur])
       ELSE UNCHANGED <<gone, phase, live, indicator, events>>
    /\ UNCHANGED <<cur, alive, retired, leases, hostOf, got, flow, shownUrl, saved, ck, next, badRedeem, foreignTaken, unread, swapped>>

\* The engine's late `.sign_in_failed` (`cancelled`) for a login that ended. The host finds no
\* login under way for it (`loginFor(i) == null`) and keeps the end it recorded. In fx it follows
\* the host's own cancel (the browser's deadline, a logout, a dropped server); the model lets it
\* follow any end, which only asks more of the host.
LateFailure(k) ==
    /\ Len(events[k]) = 1
    /\ UNCHANGED vars

\* expireLogins: the browser didn't come back in 5 minutes.
Expire(k) ==
    /\ Open(k) /\ alive[hostOf[k]] /\ live[hostOf[k]] = k
    /\ LET h == hostOf[k]
       IN /\ phase' = Ended(k)
          /\ live' = [live EXCEPT ![h] = 0]
          /\ flow' = [flow EXCEPT ![h] = 0]
          /\ indicator' = FALSE
          /\ events' = Recorded(events, k)
    /\ UNCHANGED <<cur, alive, retired, leases, hostOf, got, shownUrl, saved, ck, next, badRedeem, foreignTaken, unread, swapped, gone>>

\* A host's end: Runtime.shutdown ends its logins, each with a
\* `.sign_in_failed` that clears the shell's "Signing in".
Gone(h, ph) == [k \in Logins |-> IF hostOf[k] = h /\ Pending(k) THEN "closed" ELSE ph[k]]
SignsIn(h) == \E k \in Logins : hostOf[k] = h /\ Pending(k)
\* The logins that host's end ends in failure, each with its event.
LoggedGone(h) == [k \in Logins |-> IF hostOf[k] = h /\ Pending(k) THEN Append(events[k], "end") ELSE events[k]]
GoneIndicator(h) == IF SignsIn(h) THEN FALSE ELSE indicator

Lease ==
    /\ alive[cur] /\ leases[cur] < MaxLeases
    /\ leases' = [leases EXCEPT ![cur] = @ + 1]
    /\ UNCHANGED <<cur, alive, retired, phase, hostOf, got, live, flow, shownUrl, indicator, saved, ck, next, badRedeem, foreignTaken, unread, swapped, gone, events>>

Release(h) ==
    /\ leases[h] > 0
    /\ leases' = [leases EXCEPT ![h] = @ - 1]
    /\ IF retired[h] /\ leases[h] = 1
       THEN /\ alive' = [alive EXCEPT ![h] = FALSE]
            /\ phase' = Gone(h, phase)
            /\ live' = [live EXCEPT ![h] = 0]
            /\ flow' = [flow EXCEPT ![h] = 0]
            /\ indicator' = GoneIndicator(h)
            /\ events' = LoggedGone(h)
       ELSE UNCHANGED <<alive, phase, live, flow, indicator, unread, swapped, gone, events>>
    /\ UNCHANGED <<cur, retired, hostOf, got, shownUrl, saved, ck, next, badRedeem, foreignTaken, unread, swapped, gone>>

\* `/mcp add`, `remove`, `approve`, `reject` in the shell, applied in place,
\* that remove or change this server: dropServer ends its login with a
\* `.sign_in_failed` that clears the shell's "Signing in", and the engine's
\* flow goes with the server's old slot.
ReloadDrops ==
    /\ alive[cur]
    /\ IF SigningIn(cur)
       THEN /\ phase' = Ended(live[cur])
            /\ live' = [live EXCEPT ![cur] = 0]
            /\ indicator' = FALSE
            /\ events' = Recorded(events, live[cur])
       ELSE UNCHANGED <<phase, live, indicator, unread, swapped, gone, events>>
    /\ flow' = [flow EXCEPT ![cur] = 0]
    /\ UNCHANGED <<cur, alive, retired, leases, hostOf, got, shownUrl, saved, ck, next, badRedeem, foreignTaken, unread, swapped, gone>>

\* The same, leaving this server as it was.
ReloadKeeps == alive[cur] /\ UNCHANGED vars

\* A reload the loader can't apply in place: reloadHost replaces the host.
Replace ==
    /\ cur < MaxHosts
    /\ LET n == cur + 1
           free == leases[cur] = 0
       IN /\ cur' = n
          /\ retired' = [retired EXCEPT ![cur] = TRUE]
          /\ alive' = [alive EXCEPT ![n] = TRUE, ![cur] = ~free]
          /\ phase' = IF free THEN Gone(cur, phase) ELSE phase
          /\ live' = IF free THEN [live EXCEPT ![cur] = 0] ELSE live
          /\ flow' = IF free THEN [flow EXCEPT ![cur] = 0] ELSE flow
          /\ indicator' = IF free THEN GoneIndicator(cur) ELSE indicator
          /\ events' = IF free THEN LoggedGone(cur) ELSE events
    /\ UNCHANGED <<leases, hostOf, got, shownUrl, saved, ck, next, badRedeem, foreignTaken, unread, swapped, gone>>

Next ==
    \/ /\ \/ StartLogin
          \/ AgainLogin
          \/ \E k \in Logins : Authorize(k) \/ Handle(k) \/ Expire(k) \/ LateFailure(k) \/ Redeemed(k, TRUE) \/ Redeemed(k, FALSE) \/ Confirm(k) \/ ExpireCheck(k) \/ PickUp(k)
          \/ StoreUnreadable
          \/ Reread
          \/ Logout
          \/ \E k \in Logins, s \in States : Paste(k, s)
          \/ Lease
          \/ \E h \in Hosts : Release(h)
          \/ ReloadKeeps
          \/ ReloadDrops
          \/ Replace
       /\ KeepTaken
    \/ \E k \in Logins, s \in States, kind \in Kinds : Took(k, s, kind)
    \* Nothing more to do is not a deadlock: Next allows stuttering.
    \/ UNCHANGED vars

\* These steps keep `taken` as in Next.
Fairness ==
    /\ \A k \in Logins : WF_vars(Authorize(k) /\ KeepTaken) /\ WF_vars(Handle(k) /\ KeepTaken) /\ WF_vars(Expire(k) /\ KeepTaken)
                         /\ WF_vars((Redeemed(k, TRUE) \/ Redeemed(k, FALSE)) /\ KeepTaken) /\ WF_vars(Confirm(k) /\ KeepTaken)
    /\ \A h \in Hosts : WF_vars(Release(h) /\ KeepTaken)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety the code keeps ----

\* A token is redeemed only for a callback whose state matches the live sign-in.
RedeemOnlyLiveState == ~badRedeem

\* A listener takes only the browser's return of its own sign-in: of its
\* kind (a bridged one only a form from the bridge's origin), and carrying
\* its state.
ListenerTakesOnlyItsOwn == ~foreignTaken

\* A login's listener never outlives its host.
NoListenerWithoutHost == \A k \in Logins : Open(k) => alive[hostOf[k]]

\* Nor does a login that waits for its check request: its host's end ends it
\* too (Runtime.shutdown), with a `.sign_in_failed`.
NoPendingWithoutHost == \A k \in Logins : Pending(k) => alive[hostOf[k]]

\* One sign-in per server in each host.
OneSignInPerHost == \A h \in Hosts : Cardinality({k \in Logins : hostOf[k] = h /\ Pending(k)}) <= 1

\* "Signing in" implies a live listener, or a check request under way.
IndicatorImpliesListener == indicator => \E k \in Logins : Pending(k) /\ alive[hostOf[k]]

\* One sign-in per server, whatever hosts are alive.
OneSignInPerServer == Cardinality({k \in Logins : Pending(k)}) <= 1

\* The engine's live flow is the host's login, still under way: the browser can
\* come back to the sign-in the engine waits on (WaitingHasListener), and a return
\* the listener took is still handled.
FlowHasListener == \A h \in Hosts : flow[h] # 0 => live[h] = flow[h] /\ Open(flow[h])

\* While a login waits for the browser, its listener listens: a stray request
\* never closes it.
WaitingHasListener == \A k \in Logins : phase[k] = "open" => Listening(k)

\* Once its listener took the browser's return, the port no longer listens, while
\* the login redeems its code and checks its token: a fixed `callback_port` is free
\* for the next sign-in (Listener.accept).
NoListenerAfterReturn == \A k \in Logins : taken[k] => ~Listening(k)

\* A reload that leaves the server as it was leaves its sign-in going.
KeptSignInGoesOn == [][ReloadKeeps => \A k \in Logins : Open(k) => Open(k)']_vars

\* ---- What the server's answer decides (the fix) ----

\* "Signed in to NAME" comes only after the check request got its answer: a login
\* the server refused is never reported as signed in, and none is reported
\* before the server was asked.
SignedInOnlyAfterCheck == \A k \in Logins : ck[k].notified => ck[k].asked

\* The server never hears "Signed in" for a login it refuses.
NoticeMatchesAnswer == \A k \in Logins : ck[k].notified => ck[k].srv \notin Refusals

\* A token the server refuses is never kept in the store, when its 401 reaches fx before the save
\* (see ExpireCheck for a 401 that comes after it).
RefusedNeverSaved == \A k \in Logins : ck[k].srv \in Refusals => k \notin saved

\* So no other fx process can take a login the server refuses
\* (SharedLogins.tla's pickUpLogin).
NeverTakeRefused == \A k \in Logins : ck[k].taken => ck[k].srv \notin Refusals

\* A login the server accepted, or didn't answer (the note case), is kept and
\* reported once its request ended: the held save can't lose it.
AnsweredKeptAndReported == \A k \in Logins : (ck[k].asked /\ ck[k].srv \notin Refusals) => k \in saved /\ ck[k].notified

\* The login a sign-in holds is never replaced by one read from the store, so the
\* check request is answered for the token the person just got (the re-read
\* skips a server with a login under way).
HeldNeverReplaced == ~swapped

\* A login a logout cut off is never saved or reported afterwards: the answer to its check
\* request finds no login waiting for it.
LoggedOutNeverSaved == \A k \in gone : k \notin saved /\ ~ck[k].notified

\* ---- The log `/trace` reads ----

\* A login that ended in failure left an event: its sign-in's failure, the refusal of its
\* check request, its logout, its host's end, or a reload that dropped its server. A login
\* that was reported signed in is the one that did not fail.
FailureLeavesEvent == \A k \in Logins : (phase[k] = "closed" /\ ~ck[k].notified) => Len(events[k]) >= 1

\* A login leaves one end event, whoever reports its end first or after: the engine's late
\* failure after the host's own end adds none.
OneEndOneEvent == \A k \in Logins : Len(events[k]) <= 1

\* The reason `/trace` gives for a login is the newest event's, and it is the end's own: the
\* reason the login ended for, not a later `cancelled` of the engine's.
ProblemNamesTheEnd == \A k \in Logins : Len(events[k]) >= 1 => events[k][Len(events[k])] = "end"

\* ---- Liveness ----

\* Every login started ends: signed in, failed, expired, or gone with its host.
EveryLoginEnds == \A k \in Logins : Open(k) ~> ~Open(k)

\* The shell's "Signing in" doesn't stay once nothing signs in.
IndicatorClears == indicator ~> ~indicator

\* The check request ends the sign-in, whatever the server does (its timeout).
ConfirmingEnds == \A k \in Logins : phase[k] = "confirming" ~> phase[k] # "confirming"
====
