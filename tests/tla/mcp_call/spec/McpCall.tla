------------------------------- MODULE McpCall -------------------------------
(***************************************************************************)
(* The `fx mcp call` bridge: how a running fx session takes MCP tool calls *)
(* from shell commands. It models the pure core `step(state, event)` in    *)
(* src/core/mcp_host/mcp_call.zig. The shell around it is                 *)
(* src/core/mcp_host/mcp_call_bridge.zig; design/FINISH.md lists what is   *)
(* still open.                                                             *)
(*                                                                         *)
(* Each core event is one action with the same name: Started, Stopped,     *)
(* OwnerAdded, Follow, Unfollow, OwnerRemoved, Request, Authorized,        *)
(* CallFinished, ReplyDone, ClientGone, and QueueTimeout. An allowed       *)
(* request waits its turn in the queue, first in first out, for one of     *)
(* MaxInFlight calls. The environment acts through the values those events *)
(* carry and through Crash:                                                *)
(*   - a client can present any token: the current one, one revoked by a  *)
(*     restart or a subagent's end, or a forged one, and any version;      *)
(*   - every answer the shell owes can be late, duplicated, or name a      *)
(*     request that is gone or was never admitted (a garbage peer);        *)
(*   - a client can disconnect at any step, and a reply can be lost;       *)
(*   - the session can stop, and a subagent can end, mid-call;             *)
(*   - the process can crash at any step, which drops all core state.      *)
(* A second process is not modeled: the core lives in one fx process, and  *)
(* a second fx process has its own bridge, socket, and tokens.             *)
(*                                                                         *)
(* open, registered, followed, next, and entries are `abstract(state)` in  *)
(* the code. out is the effects the step returned, and act is the event    *)
(* the step took, recorded so the laws can name it. Tokens are names here; *)
(* in the code they are 32 random bytes the shell makes.                   *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxInFlight,   \* calls in flight at once: calling, replying, abandoned_call
    MaxEntries,    \* requests the core holds at once, in any stage
    MaxIds         \* the model's bound on requests per process

Owners == {"main", "child"}
Tokens == {"t1", "t2"}
Presented == Tokens \cup {"forged"}
Versions == {1, 2}
Ids == 0..(MaxIds - 1)
Stages == {"authorizing", "queued", "calling", "replying", "answering", "abandoned_auth", "abandoned_call"}
\* busy: the call waited its deadline for room on its MCP server, which
\* already ran its most calls, and never reached it.
Outcomes == {"ok", "tool_error", "failed", "busy"}
ReplyOutcomes == {"ok", "tool_error", "failed", "denied", "busy", "ended"}
Reasons == {"closed", "unauthorized", "unsupported_version", "not_followed", "busy"}
Drops == {"stale", "result_dropped", "reply_lost"}

Entries == [id: Ids, owner: Owners, stage: Stages]
Registrations == [owner: Owners, token: Tokens]

Effects == [kind: {"refuse"}, reason: Reasons]
           \cup [kind: {"authorize", "call"}, id: Ids, owner: Owners]
           \cup [kind: {"withdraw", "cancel"}, id: Ids]
           \cup [kind: {"reply"}, id: Ids, outcome: ReplyOutcomes]
           \cup [kind: {"log"}, id: Ids, what: Drops]

Acts == [name: {"Init", "Stopped", "Crash"}]
        \cup [name: {"Started"}, token: Tokens]
        \cup [name: {"OwnerAdded"}, owner: Owners, token: Tokens]
        \cup [name: {"Follow"}, owner: Owners]
        \cup [name: {"Unfollow"}, owner: Owners, cancel: BOOLEAN]
        \cup [name: {"OwnerRemoved"}, owner: Owners]
        \cup [name: {"Request"}, token: Presented, version: Versions]
        \cup [name: {"Authorized"}, id: Ids, allow: BOOLEAN]
        \cup [name: {"CallFinished"}, id: Ids, outcome: Outcomes]
        \cup [name: {"ReplyDone"}, id: Ids, delivered: BOOLEAN]
        \cup [name: {"ClientGone", "QueueTimeout"}, id: Ids]

VARIABLES open, registered, followed, next, entries, out, act

vars == <<open, registered, followed, next, entries, out, act>>

EntryIds == {e.id : e \in entries}
Entry(i) == CHOOSE e \in entries : e.id = i
Holds(i, stages) == i \in EntryIds /\ Entry(i).stage \in stages
InUse == {r.token : r \in registered}
RegOwners == {r.owner : r \in registered}
\* Only a planted bug admits a token nobody holds; it then acts as main, so
\* AdmitOnlyValid reports the bug instead of TLC failing on an empty CHOOSE.
TokenOwner(t) == IF \E r \in registered : r.token = t
                 THEN (CHOOSE r \in registered : r.token = t).owner
                 ELSE "main"

SetStage(i, s) == {IF e.id = i THEN [e EXCEPT !.stage = s] ELSE e : e \in entries}

\* A call holds its result in memory from its start until its reply is
\* written, and an abandoned call still runs, so these count against
\* MaxInFlight. A short answer (a denial, a busy or ended refusal) does not.
InFlightStages == {"calling", "replying", "abandoned_call"}
InFlightCount(E) == Cardinality({e \in E : e.stage \in InFlightStages})
\* `promote`: the lowest queued ids that fit in the room left, first in first out.
PromotedIds(E) ==
    LET q == {e.id : e \in {x \in E : x.stage = "queued"}}
        room == MaxInFlight - InFlightCount(E)
    IN {i \in q : Cardinality({j \in q : j < i}) < room}
Promote(E) == {IF e.id \in PromotedIds(E) THEN [e EXCEPT !.stage = "calling"] ELSE e : e \in E}
CallsFor(E) == {[kind |-> "call", id |-> e.id, owner |-> e.owner] : e \in {x \in E : x.id \in PromotedIds(E)}}
\* A step that frees room or queues a request ends by promoting.
Settle(E, O) ==
    /\ entries' = Promote(E)
    /\ out' = O \cup CallsFor(E)
Remove(i) == {e \in entries : e.id # i}
Log(i, what) == [kind |-> "log", id |-> i, what |-> what]

\* Work in flight is let go: a waiting prompt is withdrawn and a running call
\* cancelled. Each keeps its entry until the shell reports it ended. A request
\* that waits for room ran nothing, and its client hears that it ended.
Abandon(e) == CASE e.stage = "authorizing" -> [e EXCEPT !.stage = "abandoned_auth"]
                [] e.stage = "calling" -> [e EXCEPT !.stage = "abandoned_call"]
                [] e.stage = "queued" -> [e EXCEPT !.stage = "answering"]
                [] OTHER -> e
LetGo(e) == CASE e.stage = "authorizing" -> {[kind |-> "withdraw", id |-> e.id]}
              [] e.stage = "calling" -> {[kind |-> "cancel", id |-> e.id]}
              [] e.stage = "queued" -> {[kind |-> "reply", id |-> e.id, outcome |-> "ended"]}
              [] OTHER -> {}
AbandonAll(S) ==
    /\ entries' = {IF e \in S THEN Abandon(e) ELSE e : e \in entries}
    /\ out' = UNION {LetGo(e) : e \in S}

IsFollowed(o) == o = "main" \/ o \in followed

\* `refusal`: the first check a request fails, or "none".
FirstRefusal(t, v) ==
    CASE ~open -> "closed"
      [] t \notin InUse -> "unauthorized"
      [] v # 1 -> "unsupported_version"
      [] ~IsFollowed(TokenOwner(t)) -> "not_followed"
      [] Cardinality(entries) >= MaxEntries -> "busy"
      [] OTHER -> "none"

Init ==
    /\ open = FALSE
    /\ registered = {}
    /\ followed = {}
    /\ next = 0
    /\ entries = {}
    /\ out = {}
    /\ act = [name |-> "Init"]

\* The shell opened the bridge for a session and made the session's token.
\* Requests of an earlier session in this process may still be draining.
Started(t) ==
    /\ act' = [name |-> "Started", token |-> t]
    /\ out' = {}
    /\ IF open
       THEN UNCHANGED <<open, registered, followed>>
       ELSE /\ open' = TRUE
            /\ registered' = {[owner |-> "main", token |-> t]}
            /\ followed' = {}
    /\ UNCHANGED <<next, entries>>

\* The session ends (quit, /new, /resume): every token is revoked and all
\* work in flight is let go.
Stopped ==
    /\ act' = [name |-> "Stopped"]
    /\ IF open
       THEN /\ open' = FALSE
            /\ followed' = {}
            /\ registered' = {}
            /\ AbandonAll(entries)
       ELSE /\ out' = {}
            /\ UNCHANGED <<open, registered, followed, entries>>
    /\ UNCHANGED next

\* A subagent or command starts and gets its own token, initially unfollowed.
OwnerAdded(o, t) ==
    /\ act' = [name |-> "OwnerAdded", owner |-> o, token |-> t]
    /\ out' = {}
    /\ IF open /\ o \notin RegOwners /\ t \notin InUse
       THEN registered' = registered \cup {[owner |-> o, token |-> t]}
       ELSE UNCHANGED registered
    /\ UNCHANGED <<open, followed, next, entries>>

\* A shell call now follows this owner and lends its permission check.
Follow(o) ==
    /\ act' = [name |-> "Follow", owner |-> o]
    /\ out' = {}
    /\ IF o # "main" /\ o \in RegOwners
       THEN followed' = followed \cup {o}
       ELSE UNCHANGED followed
    /\ UNCHANGED <<open, registered, next, entries>>

\* A shell call stopped following this owner; with `cancel`, its work is let
\* go, while keeping the owner and its token.
Unfollow(o, cancel) ==
    /\ act' = [name |-> "Unfollow", owner |-> o, cancel |-> cancel]
    /\ IF o # "main" /\ o \in RegOwners
       THEN /\ registered' = registered
            /\ followed' = followed \ {o}
            /\ IF cancel
               THEN AbandonAll({e \in entries : e.owner = o})
               ELSE /\ out' = {}
                    /\ UNCHANGED entries
       ELSE /\ out' = {}
            /\ UNCHANGED <<registered, followed, entries>>
    /\ UNCHANGED <<open, next>>

\* A command ends: its token is revoked and its work let go. The session's
\* own owner leaves only with Stopped.
OwnerRemoved(o) ==
    /\ act' = [name |-> "OwnerRemoved", owner |-> o]
    /\ IF o # "main" /\ o \in RegOwners
       THEN /\ registered' = {r \in registered : r.owner # o}
            /\ followed' = followed \ {o}
            /\ AbandonAll({e \in entries : e.owner = o})
       ELSE /\ out' = {}
            /\ UNCHANGED <<registered, followed, entries>>
    /\ UNCHANGED <<open, next>>

\* A client sent one complete request line.
Request(t, v) ==
    /\ next < MaxIds
    /\ act' = [name |-> "Request", token |-> t, version |-> v]
    /\ LET reason == FirstRefusal(t, v) IN
       IF reason # "none"
       THEN /\ out' = {[kind |-> "refuse", reason |-> reason]}
            /\ UNCHANGED <<open, registered, followed, next, entries>>
       ELSE LET e == [id |-> next, owner |-> TokenOwner(t), stage |-> "authorizing"] IN
            /\ entries' = entries \cup {e}
            /\ next' = next + 1
            /\ out' = {[kind |-> "authorize", id |-> e.id, owner |-> e.owner]}
            /\ UNCHANGED <<open, registered, followed>>

\* The permission check answered. An allowed request joins the queue, and
\* runs at once only when it is first and a call fits.
Authorized(i, allow) ==
    /\ act' = [name |-> "Authorized", id |-> i, allow |-> allow]
    /\ CASE Holds(i, {"authorizing"}) ->
              IF allow
              THEN Settle(SetStage(i, "queued"), {})
              ELSE /\ entries' = SetStage(i, "answering")
                   /\ out' = {[kind |-> "reply", id |-> i, outcome |-> "denied"]}
         [] Holds(i, {"abandoned_auth"}) ->
              /\ entries' = Remove(i)
              /\ out' = {}
         [] OTHER ->
              /\ entries' = entries
              /\ out' = {Log(i, "stale")}
    /\ UNCHANGED <<open, registered, followed, next>>

\* The MCP call ended. A call cancelled before it finished ends "failed",
\* and one that never found room on its server ends "busy".
CallFinished(i, o) ==
    /\ act' = [name |-> "CallFinished", id |-> i, outcome |-> o]
    /\ CASE Holds(i, {"calling"}) ->
              /\ entries' = SetStage(i, "replying")
              /\ out' = {[kind |-> "reply", id |-> i, outcome |-> o]}
         [] Holds(i, {"abandoned_call"}) ->
              Settle(Remove(i), IF o \in {"failed", "busy"} THEN {} ELSE {Log(i, "result_dropped")})
         [] OTHER ->
              /\ entries' = entries
              /\ out' = {Log(i, "stale")}
    /\ UNCHANGED <<open, registered, followed, next>>

\* The shell finished writing a reply, or could not.
ReplyDone(i, delivered) ==
    /\ act' = [name |-> "ReplyDone", id |-> i, delivered |-> delivered]
    /\ IF Holds(i, {"replying", "answering"})
       THEN Settle(Remove(i), IF delivered THEN {} ELSE {Log(i, "reply_lost")})
       ELSE /\ entries' = entries
            /\ out' = {Log(i, "stale")}
    /\ UNCHANGED <<open, registered, followed, next>>

\* The client's connection closed: the command ended or was cancelled.
ClientGone(i) ==
    /\ act' = [name |-> "ClientGone", id |-> i]
    /\ CASE Holds(i, {"authorizing", "calling"}) ->
              /\ entries' = {IF e.id = i THEN Abandon(e) ELSE e : e \in entries}
              /\ out' = LetGo(Entry(i))
         [] Holds(i, {"queued"}) ->
              /\ entries' = Remove(i)
              /\ out' = {}
         [] OTHER ->
              /\ entries' = entries
              /\ out' = {}
    /\ UNCHANGED <<open, registered, followed, next>>

\* A request waited its full time for room: it ran nothing, and its client
\* hears that fx is busy and why.
QueueTimeout(i) ==
    /\ act' = [name |-> "QueueTimeout", id |-> i]
    /\ IF Holds(i, {"queued"})
       THEN /\ entries' = SetStage(i, "answering")
            /\ out' = {[kind |-> "reply", id |-> i, outcome |-> "busy"]}
       ELSE /\ entries' = entries
            /\ out' = {Log(i, "stale")}
    /\ UNCHANGED <<open, registered, followed, next>>

\* The process dies; the next one starts from the core's zero state. Its
\* clients' connections die with it.
Crash ==
    /\ act' = [name |-> "Crash"]
    /\ open' = FALSE
    /\ registered' = {}
    /\ followed' = {}
    /\ next' = 0
    /\ entries' = {}
    /\ out' = {}

Next ==
    \/ \E t \in Tokens : Started(t)
    \/ Stopped
    \/ \E o \in Owners, t \in Tokens : OwnerAdded(o, t)
    \/ \E o \in Owners : Follow(o)
    \/ \E o \in Owners, c \in BOOLEAN : Unfollow(o, c)
    \/ \E o \in Owners : OwnerRemoved(o)
    \/ \E t \in Presented, v \in Versions : Request(t, v)
    \/ \E i \in Ids, a \in BOOLEAN : Authorized(i, a)
    \/ \E i \in Ids, o \in Outcomes : CallFinished(i, o)
    \/ \E i \in Ids, d \in BOOLEAN : ReplyDone(i, d)
    \/ \E i \in Ids : ClientGone(i)
    \/ \E i \in Ids : QueueTimeout(i)
    \/ Crash

\* What the shell owes for each request it holds: a permission answer (a
\* withdrawn prompt answers too), the end of each call it started (a
\* cancelled call ends too), and the end of each reply it writes.
Answer(i) == Holds(i, {"authorizing", "abandoned_auth"}) /\ \E a \in BOOLEAN : Authorized(i, a)
Finish(i) == Holds(i, {"calling", "abandoned_call"}) /\ \E o \in Outcomes : CallFinished(i, o)
Deliver(i) == Holds(i, {"replying", "answering"}) /\ \E d \in BOOLEAN : ReplyDone(i, d)

\* The queue's deadline is not among them: room frees as calls end, so a
\* queued request drains without it (Drained).
Spec == Init /\ [][Next]_vars /\ \A i \in Ids : WF_vars(Answer(i)) /\ WF_vars(Finish(i)) /\ WF_vars(Deliver(i))

-----------------------------------------------------------------------------
(* Laws. DESIGN.md names each one and where it is enforced. Each is stated *)
(* on its own terms, not through the helpers the actions use, so a planted *)
(* bug in a helper cannot hide from the law that checks it.                *)

Live == {"authorizing", "calling"}
Advances == {<<s, s>> : s \in Stages}
            \cup {<<"authorizing", "queued">>, <<"authorizing", "calling">>, <<"authorizing", "answering">>,
                  <<"authorizing", "abandoned_auth">>, <<"queued", "calling">>, <<"queued", "answering">>,
                  <<"calling", "replying">>, <<"calling", "abandoned_call">>}
\* The events whose arrival ends an entry, by the stage it ends from.
Ends == {<<"Authorized", "abandoned_auth">>, <<"CallFinished", "abandoned_call">>, <<"ReplyDone", "replying">>,
         <<"ReplyDone", "answering">>, <<"ClientGone", "queued">>}
\* The events each stage waits for.
Expected == {<<"Authorized", "authorizing">>, <<"Authorized", "abandoned_auth">>,
             <<"CallFinished", "calling">>, <<"CallFinished", "abandoned_call">>,
             <<"ReplyDone", "replying">>, <<"ReplyDone", "answering">>,
             <<"ClientGone", "authorizing">>, <<"ClientGone", "calling">>,
             <<"ClientGone", "queued">>, <<"QueueTimeout", "queued">>}
IdEvents == {"Authorized", "CallFinished", "ReplyDone", "ClientGone", "QueueTimeout"}

TypeOK ==
    /\ open \in BOOLEAN
    /\ registered \subseteq Registrations
    /\ followed \subseteq (Owners \ {"main"})
    /\ next \in 0..MaxIds
    /\ entries \subseteq Entries
    /\ out \subseteq Effects
    /\ act \in Acts

\* L13: the table, the step's effects, and the registrations are bounded and
\* keyed: one entry per id, one token per owner, one owner per token.
Bounded ==
    /\ Cardinality(entries) <= MaxEntries
    /\ Cardinality({e \in entries : e.stage \in {"calling", "replying", "abandoned_call"}}) <= MaxInFlight
    /\ Cardinality(out) <= MaxEntries
    /\ Cardinality(out) > 1 => act.name \in {"Stopped", "Unfollow", "OwnerRemoved", "CallFinished", "ReplyDone"}
    /\ \A i \in EntryIds : Cardinality({e \in entries : e.id = i}) = 1
    /\ \A o \in Owners : Cardinality({r \in registered : r.owner = o}) <= 1
    /\ \A t \in Tokens : Cardinality({r \in registered : r.token = t}) <= 1

\* L3: every id the table holds was issued in this process.
IdsBelowNext == \A i \in EntryIds : i < next

\* L8: authorize and call effects carry the owner their request was admitted for.
EffectsCarryEntryOwner ==
    \A e \in out : e.kind \in {"authorize", "call"} =>
        \E x \in entries : x.id = e.id /\ x.owner = e.owner

\* L9: no prompt waits, no call runs, and no request waits for room for an
\* owner whose token is revoked.
LiveWorkHasOwner == \A x \in entries : x.stage \in Live \cup {"queued"} => x.owner \in {r.owner : r \in registered}

\* L10: a closed bridge holds no token and starts no prompt or call.
ClosedIsQuiet == ~open => (registered = {} /\ followed = {} /\ \A e \in out : e.kind \notin {"authorize", "call"})

\* L14: a new process starts from nothing.
CrashResets == act.name \in {"Init", "Crash"} => (~open /\ registered = {} /\ followed = {} /\ next = 0 /\ entries = {} /\ out = {})

\* L1: a request is admitted only on an open bridge, with a token in force,
\* the supported version, and room for one more entry. Its entry waits for
\* the permission check, as the token's owner.
AdmitOnlyValid ==
    [][\A i \in {e.id : e \in entries'} \ EntryIds :
          /\ act'.name = "Request"
          /\ open
          /\ \E r \in registered : r.token = act'.token
          /\ act'.version = 1
          /\ Cardinality(entries) < MaxEntries
          /\ \E e \in entries' : /\ e.id = i
                                 /\ e.stage = "authorizing"
                                 /\ \E r \in registered : r.token = act'.token /\ r.owner = e.owner]_vars

\* L2: a refused request changes nothing and gets one reason, the first check
\* it failed in the order closed, unauthorized, version, not_followed, busy. A
\* client without a token in force learns nothing about versions, followers, or load.
RefusalsAreQuiet ==
    [][(\E e \in out' : e.kind = "refuse") =>
          /\ act'.name = "Request"
          /\ Cardinality(out') = 1
          /\ UNCHANGED <<open, registered, followed, next, entries>>
          /\ LET reason == (CHOOSE e \in out' : TRUE).reason
                 known == \E r \in registered : r.token = act'.token
                 owner == TokenOwner(act'.token)
                 ok_follow == owner = "main" \/ owner \in followed
             IN /\ (reason = "closed") <=> ~open
                /\ (reason = "unauthorized") <=> (open /\ ~known)
                /\ (reason = "unsupported_version") => (open /\ known /\ act'.version # 1)
                /\ (reason = "not_followed") => (open /\ known /\ act'.version = 1 /\ ~ok_follow)
                /\ (reason = "busy") => (open /\ known /\ act'.version = 1 /\ ok_follow /\ Cardinality(entries) >= MaxEntries)]_vars

\* L3: each admission takes the next id, and only an admission or a new
\* process moves it.
FreshIds ==
    [][/\ \A e \in out' : e.kind = "authorize" => (e.id = next /\ next' = next + 1 /\ e.id \notin EntryIds)
       /\ next' # next => (act'.name = "Crash" \/ \E e \in out' : e.kind = "authorize")]_vars

\* L4: a call starts only for a request the permission check allowed: on the
\* allow itself, or later from the queue. The request moves to calling. With
\* StagesOnlyAdvance and FreshIds, each request runs at most one call.
CallOnlyWhenAllowed ==
    [][\A e \in out' : e.kind = "call" =>
          /\ \E y \in entries' : y.id = e.id /\ y.stage = "calling"
          /\ \E x \in entries :
                /\ x.id = e.id
                /\ \/ x.stage = "queued"
                   \/ x.stage = "authorizing" /\ act'.name = "Authorized" /\ act'.id = e.id /\ act'.allow]_vars

\* L5: a request's stage only moves forward, its owner never changes, and it
\* leaves the table only on the event that ends it, or with its process.
StagesOnlyAdvance ==
    [][/\ \A x \in entries, y \in entries' : x.id = y.id => (<<x.stage, y.stage>> \in Advances /\ x.owner = y.owner)
       /\ \A x \in entries : x.id \notin {e.id : e \in entries'} =>
              (act'.name = "Crash" \/ (act'.name \in IdEvents /\ act'.id = x.id /\ <<act'.name, x.stage>> \in Ends))]_vars

\* L6: a request gets a reply only on the step it starts replying, so at most
\* once.
OneReplyPerRequest ==
    [][\A e \in out' : e.kind = "reply" =>
          /\ \E x \in entries : x.id = e.id /\ x.stage \in Live \cup {"queued"}
          /\ \E y \in entries' : y.id = e.id /\ y.stage \in {"replying", "answering"}]_vars

\* L7: the reply says what happened: the call's own outcome, a denial, a wait
\* for room that ran out, or an end that let a waiting request go.
ReplyMatchesOutcome ==
    [][\A e \in out' : e.kind = "reply" =>
          \/ act'.name = "CallFinished" /\ act'.id = e.id /\ e.outcome = act'.outcome
          \/ act'.name = "Authorized" /\ act'.id = e.id /\ ~act'.allow /\ e.outcome = "denied"
          \/ act'.name = "QueueTimeout" /\ act'.id = e.id /\ e.outcome = "busy"
          \/ act'.name \in {"Stopped", "OwnerRemoved", "Unfollow"} /\ e.outcome = "ended"]_vars

\* L11: an answer for a request that is gone, or that its stage does not wait
\* for (late, duplicated, or garbage), changes nothing and is logged. A
\* disconnect after the work ended is expected and says nothing.
StaleIsQuiet ==
    [][(act'.name \in IdEvents /\ ~\E x \in entries : x.id = act'.id /\ <<act'.name, x.stage>> \in Expected) =>
          /\ UNCHANGED <<open, registered, followed, next, entries>>
          /\ out' = IF act'.name = "ClientGone" THEN {} ELSE {[kind |-> "log", id |-> act'.id, what |-> "stale"]}]_vars

\* L12: user data the core drops is logged with its request id: a result for
\* a client that is gone, and a reply that could not be written.
DroppedStateIsLogged ==
    [][/\ (act'.name = "CallFinished" /\ act'.outcome \notin {"failed", "busy"} /\ \E x \in entries : x.id = act'.id /\ x.stage = "abandoned_call")
             => [kind |-> "log", id |-> act'.id, what |-> "result_dropped"] \in out'
       /\ (act'.name = "ReplyDone" /\ ~act'.delivered /\ \E x \in entries : x.id = act'.id /\ x.stage = "replying")
             => [kind |-> "log", id |-> act'.id, what |-> "reply_lost"] \in out']_vars

\* L15: every request the core admits leaves the table, given the answers the
\* shell owes.
Drained == \A i \in Ids : (i \in EntryIds) ~> (i \notin EntryIds)

\* L16: an admission happens only for main or a followed owner.
AdmitOnlyFollowed ==
    [][\A i \in {e.id : e \in entries'} \ EntryIds :
          \E e \in entries' : e.id = i /\ (e.owner = "main" \/ e.owner \in followed)]_vars

\* L17: Unfollow never removes the owner or revokes its token.
UnfollowKeepsOwner ==
    [][act'.name = "Unfollow" => registered' = registered]_vars

\* L18: after Unfollow with cancel, no entry of that owner is authorizing,
\* calling, or waiting for room.
CancelLetsGo ==
    [][(act'.name = "Unfollow" /\ act'.owner # "main" /\ act'.cancel) =>
          ~\E e \in entries' : e.owner = act'.owner /\ e.stage \in Live \cup {"queued"}]_vars

\* L19: first in first out: a request that starts its call never passes a
\* queued request with a lower id, so no request jumps the queue.
FifoPromotion ==
    [][\A y \in entries' :
          (y.stage = "calling" /\ ~\E x \in entries : x.id = y.id /\ x.stage = "calling")
              => ~\E z \in entries' : z.stage = "queued" /\ z.id < y.id]_vars

\* L20: room is never left idle while a request is queued.
WorkConserving ==
    (\E e \in entries : e.stage = "queued")
        => Cardinality({e \in entries : e.stage \in {"calling", "replying", "abandoned_call"}}) = MaxInFlight

\* L21: a request whose client left starts no more work: after ClientGone its
\* entry no longer waits for a prompt, a call, or room.
GoneLetsGo ==
    [][act'.name = "ClientGone" =>
          ~\E e \in entries' : e.id = act'.id /\ e.stage \in Live \cup {"queued"}]_vars

-----------------------------------------------------------------------------
\* MCQueue.cfg's environment. Its three entries let two requests wait at once,
\* which FifoPromotion needs, and it keeps only the events that move the queue:
\* the session's own valid requests, each answer the shell owes once, a
\* disconnect at any stage, and the session's stop and start. MCMcpCall.cfg
\* checks every other fault with two entries.
QueueFocus ==
    /\ act'.name \notin {"OwnerAdded", "Follow", "Unfollow", "OwnerRemoved", "Crash"}
    /\ act'.name = "Request" => (act'.token \in InUse /\ act'.version = 1)
    /\ act'.name \in IdEvents \ {"ClientGone"} =>
           \E x \in entries : x.id = act'.id /\ <<act'.name, x.stage>> \in Expected
=============================================================================
