------------------------------- MODULE McpCall -------------------------------
(***************************************************************************)
(* The `fx mcp call` bridge: how a running fx session takes MCP tool calls *)
(* from shell commands. It models the pure core `step(state, event)` in    *)
(* src/core/tool_bridge/core.zig. The shell around it is                  *)
(* src/core/tool_bridge/bridge.zig; design/FINISH.md lists what is         *)
(* still open.                                                             *)
(*                                                                         *)
(* Each core event is one action with the same name: Started, Stopped,     *)
(* OwnerAdded, OwnerRemoved, TurnStarted, TurnEnded, Request, Authorized,  *)
(* CallFinished, ReplyDone, ClientGone, QueueTimeout, and TurnWaitTimeout. *)
(* An owner is a command; it acts for the agent that ran it, whose         *)
(* permission check it uses for its whole life, so no shell call has to    *)
(* follow it. A check that needs a person when none can answer (an editor  *)
(* between prompt turns) waits for that agent's next turn. An allowed      *)
(* request waits its turn in the queue, first in first out, for one of     *)
(* MaxInFlight calls. The environment acts through the values those events *)
(* carry and through Crash:                                                *)
(*   - a client can present any token: the current one, one revoked by a  *)
(*     restart or a subagent's end, or a forged one, and any version;      *)
(*   - every answer the shell owes can be late, duplicated, or name a      *)
(*     request that is gone or was never admitted (a garbage peer);        *)
(*   - a client can disconnect at any step, and a reply can be lost;       *)
(*   - the session can stop, and a command can end, mid-call;              *)
(*   - an agent's turns can start and end at any step;                     *)
(*   - the process can crash at any step, which drops all core state.      *)
(* A second process is not modeled: the core lives in one fx process, and  *)
(* a second fx process has its own bridge, socket, and tokens.             *)
(*                                                                         *)
(* A command may also ask about its own session with a context request     *)
(* (ContextRequest): hello, info, or status. The core takes it, and the    *)
(* drivers walk MCContext.cfg against it. It is checked like a request     *)
(* (closed, token, version) but takes no entry, no room, and no turn, and  *)
(* never reaches the permission check or a call: it is answered in its     *)
(* own step with the session and agent of the token's owner. status also   *)
(* sets the owner's one status, which leaves with the owner. Each owner    *)
(* belongs to one session, so two sessions in one process (ACP) each hear  *)
(* about their own. ContextOps and Sessions bound this part; MCContext.cfg *)
(* and TraceMcpCall.cfg check it, and the other configs set                *)
(* ContextOps = {}.                                                        *)
(*                                                                         *)
(* open, registered, turning, next, and entries are `abstract(state)` in   *)
(* the code. out is the effects the step returned, and act is the event    *)
(* the step took, recorded so the laws can name it. Tokens are names here; *)
(* in the code they are 32 random bytes the shell makes.                   *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxInFlight,   \* calls in flight at once: calling, replying, abandoned_call
    MaxEntries,    \* requests the core holds at once, in any stage
    MaxIds,        \* the model's bound on requests per process
    ContextOps,    \* the context requests a client may send
    Sessions       \* the sessions in the process; the bridge's own owner is in s1

Ops == {"hello", "info", "status"}
ASSUME ContextOps \subseteq Ops
ASSUME "s1" \in Sessions

Owners == {"main", "child"}
Agents == {"a1", "a2"}
Tokens == {"t1", "t2"}
Presented == Tokens \cup {"forged"}
Versions == {1, 2}
Ids == 0..(MaxIds - 1)
Stages == {"authorizing", "awaiting_turn", "queued", "calling", "replying", "answering", "abandoned_auth", "abandoned_call"}
\* busy: the call waited its deadline for room on its MCP server, which
\* already ran its most calls, and never reached it.
Outcomes == {"ok", "tool_error", "failed", "busy"}
\* no_turn: the check needed a person, and no turn of the agent came to ask
\* one before the wait ran out.
ReplyOutcomes == {"ok", "tool_error", "failed", "denied", "busy", "ended", "no_turn"}
\* needs_turn: the check needs a person, and none can answer until the
\* agent's next turn.
Decisions == {"allow", "deny", "needs_turn"}
Reasons == {"closed", "unauthorized", "unsupported_version", "busy"}
Drops == {"stale", "result_dropped", "reply_lost"}

Entries == [id: Ids, owner: Owners, stage: Stages]
Registrations == [owner: Owners, token: Tokens, agent: Agents, session: Sessions]

Effects == [kind: {"refuse"}, reason: Reasons]
           \cup [kind: {"authorize", "call"}, id: Ids, owner: Owners]
           \cup [kind: {"withdraw", "cancel"}, id: Ids]
           \cup [kind: {"reply"}, id: Ids, outcome: ReplyOutcomes]
           \cup [kind: {"log"}, id: Ids, what: Drops]
           \cup [kind: {"answer"}, op: Ops, owner: Owners, session: Sessions, agent: Agents]

Acts == [name: {"Init", "Stopped", "Crash"}]
        \cup [name: {"Started"}, token: Tokens]
        \cup [name: {"OwnerAdded"}, owner: Owners, token: Tokens, agent: Agents, session: Sessions]
        \cup [name: {"OwnerRemoved"}, owner: Owners]
        \cup [name: {"TurnStarted", "TurnEnded"}, agent: Agents]
        \cup [name: {"Request"}, token: Presented, version: Versions]
        \cup [name: {"Authorized"}, id: Ids, decision: Decisions]
        \cup [name: {"CallFinished"}, id: Ids, outcome: Outcomes]
        \cup [name: {"ReplyDone"}, id: Ids, delivered: BOOLEAN]
        \cup [name: {"ClientGone", "QueueTimeout", "TurnWaitTimeout"}, id: Ids]
        \cup [name: {"ContextRequest"}, token: Presented, version: Versions, op: Ops]

\* statuses: how many statuses each owner holds; the design keeps at most one.
VARIABLES open, registered, turning, next, entries, out, act, statuses

vars == <<open, registered, turning, next, entries, out, act, statuses>>
NoStatus == [o \in Owners |-> 0]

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
\* The agent an owner acts for. Only a registered owner holds a live entry
\* (LiveWorkHasOwner); a gone one acts for no agent.
AgentOf(o) == IF \E r \in registered : r.owner = o
              THEN (CHOOSE r \in registered : r.owner = o).agent
              ELSE "none"
\* The session an owner belongs to; a gone owner belongs to none.
SessionOf(o) == IF \E r \in registered : r.owner = o
                THEN (CHOOSE r \in registered : r.owner = o).session
                ELSE "none"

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
                [] e.stage \in {"queued", "awaiting_turn"} -> [e EXCEPT !.stage = "answering"]
                [] OTHER -> e
LetGo(e) == CASE e.stage = "authorizing" -> {[kind |-> "withdraw", id |-> e.id]}
              [] e.stage = "calling" -> {[kind |-> "cancel", id |-> e.id]}
              [] e.stage \in {"queued", "awaiting_turn"} -> {[kind |-> "reply", id |-> e.id, outcome |-> "ended"]}
              [] OTHER -> {}
AbandonAll(S) ==
    /\ entries' = {IF e \in S THEN Abandon(e) ELSE e : e \in entries}
    /\ out' = UNION {LetGo(e) : e \in S}

\* `refusal`: the first check a request fails, or "none".
FirstRefusal(t, v) ==
    CASE ~open -> "closed"
      [] t \notin InUse -> "unauthorized"
      [] v # 1 -> "unsupported_version"
      [] Cardinality(entries) >= MaxEntries -> "busy"
      [] OTHER -> "none"

\* `context_refusal`: a request's checks but the last. A context request
\* takes no entry, so it is never busy.
ContextRefusal(t, v) ==
    LET reason == FirstRefusal(t, v) IN IF reason = "busy" THEN "none" ELSE reason

Init ==
    /\ open = FALSE
    /\ registered = {}
    /\ turning = {}
    /\ next = 0
    /\ entries = {}
    /\ out = {}
    /\ act = [name |-> "Init"]
    /\ statuses = NoStatus

\* The shell opened the bridge and made its own token, which acts for agent
\* a1. Requests of an earlier run in this process may still be draining. An
\* agent's turn outlives the bridge, so turning stays.
Started(t) ==
    /\ act' = [name |-> "Started", token |-> t]
    /\ out' = {}
    /\ IF open
       THEN UNCHANGED <<open, registered>>
       ELSE /\ open' = TRUE
            /\ registered' = {[owner |-> "main", token |-> t, agent |-> "a1", session |-> "s1"]}
    /\ UNCHANGED <<turning, next, entries, statuses>>

\* The bridge stops after its last command: every token is revoked and all
\* work in flight is let go.
Stopped ==
    /\ act' = [name |-> "Stopped"]
    /\ IF open
       THEN /\ open' = FALSE
            /\ registered' = {}
            /\ AbandonAll(entries)
            /\ statuses' = NoStatus
       ELSE /\ out' = {}
            /\ UNCHANGED <<open, registered, entries, statuses>>
    /\ UNCHANGED <<turning, next>>

\* A command starts and gets its own token, acting for the agent that ran it
\* in session s.
OwnerAdded(o, t, a, s) ==
    /\ act' = [name |-> "OwnerAdded", owner |-> o, token |-> t, agent |-> a, session |-> s]
    /\ out' = {}
    /\ IF open /\ o \notin RegOwners /\ t \notin InUse
       THEN registered' = registered \cup {[owner |-> o, token |-> t, agent |-> a, session |-> s]}
       ELSE UNCHANGED registered
    /\ UNCHANGED <<open, turning, next, entries, statuses>>

\* A command ends: its token is revoked and its work let go. The bridge's
\* own owner leaves only with Stopped.
OwnerRemoved(o) ==
    /\ act' = [name |-> "OwnerRemoved", owner |-> o]
    /\ IF o # "main" /\ o \in RegOwners
       THEN /\ registered' = {r \in registered : r.owner # o}
            /\ AbandonAll({e \in entries : e.owner = o})
            /\ statuses' = [statuses EXCEPT ![o] = 0]
       ELSE /\ out' = {}
            /\ UNCHANGED <<registered, entries, statuses>>
    /\ UNCHANGED <<open, turning, next>>

\* A turn of agent a starts, so a person can answer its prompts: each of its
\* requests that waits for a turn is checked again, with the agent's rules
\* as they are now.
TurnStarted(a) ==
    /\ act' = [name |-> "TurnStarted", agent |-> a]
    /\ turning' = turning \cup {a}
    /\ LET waiting == {e \in entries : e.stage = "awaiting_turn" /\ AgentOf(e.owner) = a} IN
       /\ entries' = {IF e \in waiting THEN [e EXCEPT !.stage = "authorizing"] ELSE e : e \in entries}
       /\ out' = {[kind |-> "authorize", id |-> e.id, owner |-> e.owner] : e \in waiting}
    /\ UNCHANGED <<open, registered, next, statuses>>

\* The turn ends; requests that need a person wait for the next one.
TurnEnded(a) ==
    /\ act' = [name |-> "TurnEnded", agent |-> a]
    /\ turning' = turning \ {a}
    /\ out' = {}
    /\ UNCHANGED <<open, registered, next, entries, statuses>>

\* A client sent one complete request line.
Request(t, v) ==
    /\ next < MaxIds
    /\ act' = [name |-> "Request", token |-> t, version |-> v]
    /\ LET reason == FirstRefusal(t, v) IN
       IF reason # "none"
       THEN /\ out' = {[kind |-> "refuse", reason |-> reason]}
            /\ UNCHANGED <<open, registered, turning, next, entries>>
       ELSE LET e == [id |-> next, owner |-> TokenOwner(t), stage |-> "authorizing"] IN
            /\ entries' = entries \cup {e}
            /\ next' = next + 1
            /\ out' = {[kind |-> "authorize", id |-> e.id, owner |-> e.owner]}
            /\ UNCHANGED <<open, registered, turning>>
    /\ UNCHANGED statuses

\* A client asked about its own session. It is checked like a request, but
\* it takes no entry, so it is never busy and never waits; it is answered at
\* once with the session and agent of the token's owner. status also sets
\* the owner's one status: the latest replaces the one before.
ContextRequest(t, v, op) ==
    /\ act' = [name |-> "ContextRequest", token |-> t, version |-> v, op |-> op]
    /\ LET reason == ContextRefusal(t, v) IN
       IF reason # "none"
       THEN /\ out' = {[kind |-> "refuse", reason |-> reason]}
            /\ UNCHANGED statuses
       ELSE LET o == TokenOwner(t) IN
            /\ out' = {[kind |-> "answer", op |-> op, owner |-> o, session |-> SessionOf(o), agent |-> AgentOf(o)]}
            /\ statuses' = IF op = "status" THEN [statuses EXCEPT ![o] = 1] ELSE statuses
    /\ UNCHANGED <<open, registered, turning, next, entries>>

\* The permission check answered. An allowed request joins the queue, and
\* runs at once only when it is first and a call fits. A check that needs a
\* person waits for its agent's next turn; when a turn of that agent already
\* runs, it started after this check began, so the check runs again at once.
Authorized(i, d) ==
    /\ act' = [name |-> "Authorized", id |-> i, decision |-> d]
    /\ CASE Holds(i, {"authorizing"}) ->
              (CASE d = "allow" -> Settle(SetStage(i, "queued"), {})
                 [] d = "deny" ->
                      /\ entries' = SetStage(i, "answering")
                      /\ out' = {[kind |-> "reply", id |-> i, outcome |-> "denied"]}
                 [] OTHER ->
                      IF AgentOf(Entry(i).owner) \in turning
                      THEN /\ entries' = entries
                           /\ out' = {[kind |-> "authorize", id |-> i, owner |-> Entry(i).owner]}
                      ELSE /\ entries' = SetStage(i, "awaiting_turn")
                           /\ out' = {})
         [] Holds(i, {"abandoned_auth"}) ->
              /\ entries' = Remove(i)
              /\ out' = {}
         [] OTHER ->
              /\ entries' = entries
              /\ out' = {Log(i, "stale")}
    /\ UNCHANGED <<open, registered, turning, next, statuses>>

\* The MCP call ended. A call cancelled before it finished ends "failed",
\* and one that never found room on its server or found its target held ends "busy".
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
    /\ UNCHANGED <<open, registered, turning, next, statuses>>

\* The shell finished writing a reply, or could not.
ReplyDone(i, delivered) ==
    /\ act' = [name |-> "ReplyDone", id |-> i, delivered |-> delivered]
    /\ IF Holds(i, {"replying", "answering"})
       THEN Settle(Remove(i), IF delivered THEN {} ELSE {Log(i, "reply_lost")})
       ELSE /\ entries' = entries
            /\ out' = {Log(i, "stale")}
    /\ UNCHANGED <<open, registered, turning, next, statuses>>

\* The client's connection closed: the command ended or was cancelled. A
\* request that waits for room or for a turn ran nothing, so it just leaves.
ClientGone(i) ==
    /\ act' = [name |-> "ClientGone", id |-> i]
    /\ CASE Holds(i, {"authorizing", "calling"}) ->
              /\ entries' = {IF e.id = i THEN Abandon(e) ELSE e : e \in entries}
              /\ out' = LetGo(Entry(i))
         [] Holds(i, {"queued", "awaiting_turn"}) ->
              /\ entries' = Remove(i)
              /\ out' = {}
         [] OTHER ->
              /\ entries' = entries
              /\ out' = {}
    /\ UNCHANGED <<open, registered, turning, next, statuses>>

\* A request waited its full time for room: it ran nothing, and its client
\* hears that fx is busy and why.
QueueTimeout(i) ==
    /\ act' = [name |-> "QueueTimeout", id |-> i]
    /\ IF Holds(i, {"queued"})
       THEN /\ entries' = SetStage(i, "answering")
            /\ out' = {[kind |-> "reply", id |-> i, outcome |-> "busy"]}
       ELSE /\ entries' = entries
            /\ out' = {Log(i, "stale")}
    /\ UNCHANGED <<open, registered, turning, next, statuses>>

\* A request waited its full time for a turn of its agent: it ran nothing,
\* and its client hears that it needed a person and no turn came to ask.
TurnWaitTimeout(i) ==
    /\ act' = [name |-> "TurnWaitTimeout", id |-> i]
    /\ IF Holds(i, {"awaiting_turn"})
       THEN /\ entries' = SetStage(i, "answering")
            /\ out' = {[kind |-> "reply", id |-> i, outcome |-> "no_turn"]}
       ELSE /\ entries' = entries
            /\ out' = {Log(i, "stale")}
    /\ UNCHANGED <<open, registered, turning, next, statuses>>

\* The process dies; the next one starts from the core's zero state. Its
\* clients' connections and its agents' turns die with it.
Crash ==
    /\ act' = [name |-> "Crash"]
    /\ open' = FALSE
    /\ registered' = {}
    /\ turning' = {}
    /\ next' = 0
    /\ entries' = {}
    /\ out' = {}
    /\ statuses' = NoStatus

Next ==
    \/ \E t \in Tokens : Started(t)
    \/ Stopped
    \/ \E o \in Owners, t \in Tokens, a \in Agents, s \in Sessions : OwnerAdded(o, t, a, s)
    \/ \E o \in Owners : OwnerRemoved(o)
    \/ \E a \in Agents : TurnStarted(a) \/ TurnEnded(a)
    \/ \E t \in Presented, v \in Versions : Request(t, v)
    \/ \E i \in Ids, d \in Decisions : Authorized(i, d)
    \/ \E i \in Ids, o \in Outcomes : CallFinished(i, o)
    \/ \E i \in Ids, d \in BOOLEAN : ReplyDone(i, d)
    \/ \E i \in Ids : ClientGone(i)
    \/ \E i \in Ids : QueueTimeout(i)
    \/ \E i \in Ids : TurnWaitTimeout(i)
    \/ \E t \in Presented, v \in Versions, op \in ContextOps : ContextRequest(t, v, op)
    \/ Crash

\* What the shell owes for each request it holds: a permission answer (a
\* withdrawn prompt answers too), the end of each call it started (a
\* cancelled call ends too), the end of each reply it writes, and the end of
\* each wait for a turn, which has a deadline.
Answer(i) == Holds(i, {"authorizing", "abandoned_auth"}) /\ \E d \in Decisions : Authorized(i, d)
Finish(i) == Holds(i, {"calling", "abandoned_call"}) /\ \E o \in Outcomes : CallFinished(i, o)
Deliver(i) == Holds(i, {"replying", "answering"}) /\ \E d \in BOOLEAN : ReplyDone(i, d)
\* A check eventually decides: a person answers or the review decides. Its
\* request can go back and forth between checking and waiting for a turn as
\* turns start and end, so this, like the turn wait's deadline, is strong:
\* the wait's deadline counts every period the request waits.
Decide(i) == Holds(i, {"authorizing"}) /\ \E d \in {"allow", "deny"} : Authorized(i, d)
EndWait(i) == Holds(i, {"awaiting_turn"}) /\ TurnWaitTimeout(i)

\* The queue's deadline is not among them: room frees as calls end, so a
\* queued request drains without it (Drained).
Spec == Init /\ [][Next]_vars
        /\ \A i \in Ids : WF_vars(Answer(i)) /\ WF_vars(Finish(i)) /\ WF_vars(Deliver(i))
                          /\ SF_vars(Decide(i)) /\ SF_vars(EndWait(i))

-----------------------------------------------------------------------------
(* Laws. DESIGN.md names each one and where it is enforced. Each is stated *)
(* on its own terms, not through the helpers the actions use, so a planted *)
(* bug in a helper cannot hide from the law that checks it.                *)

Live == {"authorizing", "calling"}
\* Stages that ran nothing and wait: for room, or for a turn.
Waiting == {"queued", "awaiting_turn"}
Advances == {<<s, s>> : s \in Stages}
            \cup {<<"authorizing", "queued">>, <<"authorizing", "calling">>, <<"authorizing", "answering">>,
                  <<"authorizing", "abandoned_auth">>, <<"queued", "calling">>, <<"queued", "answering">>,
                  <<"calling", "replying">>, <<"calling", "abandoned_call">>,
                  <<"authorizing", "awaiting_turn">>, <<"awaiting_turn", "authorizing">>,
                  <<"awaiting_turn", "answering">>}
\* The events whose arrival ends an entry, by the stage it ends from.
Ends == {<<"Authorized", "abandoned_auth">>, <<"CallFinished", "abandoned_call">>, <<"ReplyDone", "replying">>,
         <<"ReplyDone", "answering">>, <<"ClientGone", "queued">>, <<"ClientGone", "awaiting_turn">>}
\* The events each stage waits for.
Expected == {<<"Authorized", "authorizing">>, <<"Authorized", "abandoned_auth">>,
             <<"CallFinished", "calling">>, <<"CallFinished", "abandoned_call">>,
             <<"ReplyDone", "replying">>, <<"ReplyDone", "answering">>,
             <<"ClientGone", "authorizing">>, <<"ClientGone", "calling">>,
             <<"ClientGone", "queued">>, <<"QueueTimeout", "queued">>,
             <<"ClientGone", "awaiting_turn">>, <<"TurnWaitTimeout", "awaiting_turn">>}
IdEvents == {"Authorized", "CallFinished", "ReplyDone", "ClientGone", "QueueTimeout", "TurnWaitTimeout"}

TypeOK ==
    /\ open \in BOOLEAN
    /\ registered \subseteq Registrations
    /\ turning \subseteq Agents
    /\ next \in 0..MaxIds
    /\ entries \subseteq Entries
    /\ out \subseteq Effects
    /\ act \in Acts
    /\ statuses \in [Owners -> 0..2]

\* L13: the table, the step's effects, and the registrations are bounded and
\* keyed: one entry per id, one token per owner, one owner per token.
Bounded ==
    /\ Cardinality(entries) <= MaxEntries
    /\ Cardinality({e \in entries : e.stage \in {"calling", "replying", "abandoned_call"}}) <= MaxInFlight
    /\ Cardinality(out) <= MaxEntries
    /\ Cardinality(out) > 1 => act.name \in {"Stopped", "OwnerRemoved", "TurnStarted", "CallFinished", "ReplyDone"}
    /\ \A i \in EntryIds : Cardinality({e \in entries : e.id = i}) = 1
    /\ \A o \in Owners : Cardinality({r \in registered : r.owner = o}) <= 1
    /\ \A t \in Tokens : Cardinality({r \in registered : r.token = t}) <= 1

\* L3: every id the table holds was issued in this process.
IdsBelowNext == \A i \in EntryIds : i < next

\* L8: authorize and call effects carry the owner their request was admitted for.
EffectsCarryEntryOwner ==
    \A e \in out : e.kind \in {"authorize", "call"} =>
        \E x \in entries : x.id = e.id /\ x.owner = e.owner

\* L9: no prompt waits, no call runs, and no request waits for room or for a
\* turn for an owner whose token is revoked.
LiveWorkHasOwner == \A x \in entries : x.stage \in Live \cup Waiting => x.owner \in {r.owner : r \in registered}

\* L10: a closed bridge holds no token and starts no prompt or call.
ClosedIsQuiet == ~open => (registered = {} /\ \A e \in out : e.kind \notin {"authorize", "call"})

\* L14: a new process starts from nothing.
CrashResets == act.name \in {"Init", "Crash"} => (~open /\ registered = {} /\ turning = {} /\ next = 0 /\ entries = {} /\ out = {})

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
\* it failed in the order closed, unauthorized, version, busy. A client
\* without a token in force learns nothing about versions or load. No refusal
\* waits on a shell call: a command's token is enough (B13).
RefusalsAreQuiet ==
    [][(\E e \in out' : e.kind = "refuse") =>
          /\ act'.name \in {"Request", "ContextRequest"}
          /\ Cardinality(out') = 1
          /\ UNCHANGED <<open, registered, turning, next, entries>>
          /\ LET reason == (CHOOSE e \in out' : TRUE).reason
                 known == \E r \in registered : r.token = act'.token
             IN /\ (reason = "closed") <=> ~open
                /\ (reason = "unauthorized") <=> (open /\ ~known)
                /\ (reason = "unsupported_version") <=> (open /\ known /\ act'.version # 1)
                /\ (reason = "busy") <=> (open /\ known /\ act'.version = 1 /\ Cardinality(entries) >= MaxEntries)]_vars

\* L3: each admission takes the next id, and only an admission or a new
\* process moves it. A check that runs again names a request the table holds.
FreshIds ==
    [][/\ act'.name = "Request" => \A e \in out' : e.kind = "authorize" => (e.id = next /\ next' = next + 1 /\ e.id \notin EntryIds)
       /\ act'.name # "Request" => \A e \in out' : e.kind = "authorize" => e.id \in EntryIds
       /\ next' # next => (act'.name = "Crash" \/ (act'.name = "Request" /\ \E e \in out' : e.kind = "authorize"))]_vars

\* L4: a call starts only for a request the permission check allowed: on the
\* allow itself, or later from the queue. The request moves to calling. With
\* StagesOnlyAdvance and FreshIds, each request runs at most one call.
CallOnlyWhenAllowed ==
    [][\A e \in out' : e.kind = "call" =>
          /\ \E y \in entries' : y.id = e.id /\ y.stage = "calling"
          /\ \E x \in entries :
                /\ x.id = e.id
                /\ \/ x.stage = "queued"
                   \/ x.stage = "authorizing" /\ act'.name = "Authorized" /\ act'.id = e.id /\ act'.decision = "allow"]_vars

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
          /\ \E x \in entries : x.id = e.id /\ x.stage \in Live \cup Waiting
          /\ \E y \in entries' : y.id = e.id /\ y.stage \in {"replying", "answering"}]_vars

\* L7: the reply says what happened: the call's own outcome, a denial, a wait
\* for room or for a turn that ran out, or an end that let a waiting request go.
ReplyMatchesOutcome ==
    [][\A e \in out' : e.kind = "reply" =>
          \/ act'.name = "CallFinished" /\ act'.id = e.id /\ e.outcome = act'.outcome
          \/ act'.name = "Authorized" /\ act'.id = e.id /\ act'.decision = "deny" /\ e.outcome = "denied"
          \/ act'.name = "QueueTimeout" /\ act'.id = e.id /\ e.outcome = "busy"
          \/ act'.name = "TurnWaitTimeout" /\ act'.id = e.id /\ e.outcome = "no_turn"
          \/ act'.name \in {"Stopped", "OwnerRemoved"} /\ e.outcome = "ended"]_vars

\* L11: an answer for a request that is gone, or that its stage does not wait
\* for (late, duplicated, or garbage), changes nothing and is logged. A
\* disconnect after the work ended is expected and says nothing.
StaleIsQuiet ==
    [][(act'.name \in IdEvents /\ ~\E x \in entries : x.id = act'.id /\ <<act'.name, x.stage>> \in Expected) =>
          /\ UNCHANGED <<open, registered, turning, next, entries>>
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

\* L16: no request waits for a turn while a turn of its agent runs, so a
\* turn that starts while its check runs is never missed.
NoLostTurn == \A x \in entries : x.stage = "awaiting_turn" => AgentOf(x.owner) \notin turning

\* L17: a request starts waiting for a turn only when its check needed a
\* person and no turn of its agent ran.
WaitOnlyWithoutTurn ==
    [][\A y \in entries' :
          (y.stage = "awaiting_turn" /\ ~\E x \in entries : x.id = y.id /\ x.stage = "awaiting_turn")
              => /\ act'.name = "Authorized" /\ act'.id = y.id /\ act'.decision = "needs_turn"
                 /\ \E r \in registered : r.owner = y.owner /\ r.agent \notin turning]_vars

\* L18: a turn's start checks again every request of its agent that waited
\* for one, with an authorize effect for each.
TurnRechecks ==
    [][act'.name = "TurnStarted" =>
          \A x \in entries :
              (x.stage = "awaiting_turn" /\ \E r \in registered : r.owner = x.owner /\ r.agent = act'.agent)
                  => /\ [kind |-> "authorize", id |-> x.id, owner |-> x.owner] \in out'
                     /\ \E y \in entries' : y.id = x.id /\ y.stage = "authorizing"]_vars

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
\* entry no longer waits for a prompt, a call, room, or a turn.
GoneLetsGo ==
    [][act'.name = "ClientGone" =>
          ~\E e \in entries' : e.id = act'.id /\ e.stage \in Live \cup Waiting]_vars

\* L22: a context request with a token in force, the supported version, and
\* an open bridge is answered in its own step: it waits for no room and no
\* turn, and is never refused busy, however full the table is.
ContextNeverWaits ==
    [][(act'.name = "ContextRequest" /\ open /\ act'.version = 1 /\ \E r \in registered : r.token = act'.token)
          => \E e \in out' : e.kind = "answer" /\ e.op = act'.op]_vars

\* L23: an answer names exactly the session and agent of the token's owner,
\* so two sessions in one process each hear about their own.
ContextNamesOwnSession ==
    [][\A e \in out' : e.kind = "answer" =>
          /\ act'.name = "ContextRequest"
          /\ \E r \in registered : /\ r.token = act'.token
                                    /\ r.owner = e.owner
                                    /\ r.session = e.session
                                    /\ r.agent = e.agent]_vars

\* L24: a context request never acts: it starts no permission check and no
\* call, and adds no entry and takes no id.
ContextNeverActs ==
    [][act'.name = "ContextRequest" =>
          /\ \A e \in out' : e.kind \notin {"authorize", "call"}
          /\ entries' = entries
          /\ next' = next]_vars

\* L25: each owner holds at most one status, and only while it is
\* registered: OwnerRemoved, Stopped, and Crash take it away.
StatusBounded ==
    \A o \in Owners : /\ statuses[o] <= 1
                      /\ (~\E r \in registered : r.owner = o) => statuses[o] = 0

\* L26: a refused context request (closed, a token not in force, another
\* version) changes no status.
RefusedContextChangesNothing ==
    [][(act'.name = "ContextRequest" /\ \E e \in out' : e.kind = "refuse") => statuses' = statuses]_vars

\* L27: as L1 admits a request, a context request is answered only on an
\* open bridge, with a token in force and the supported version.
ContextAnswersOnlyValid ==
    [][(\E e \in out' : e.kind = "answer") =>
          /\ act'.name = "ContextRequest"
          /\ open
          /\ \E r \in registered : r.token = act'.token
          /\ act'.version = 1]_vars

\* L28: a command's end revokes its token at once: after OwnerRemoved, the
\* owner holds no registration, so a request with its token is refused.
CommandEndRevokes ==
    [][(act'.name = "OwnerRemoved" /\ act'.owner # "main") => ~\E r \in registered' : r.owner = act'.owner]_vars

\* L29: only an answered status sets a status, and it sets its owner's. A
\* command's end clears only its own status, and a stop or a crash clears
\* every status. An answered hello or info, and every other act, leaves
\* every status as it is.
StatusOnlyFromStatus ==
    [][/\ \A e \in out' : (e.kind = "answer" /\ e.op = "status") => statuses'[e.owner] = 1
       /\ act'.name \in {"Stopped", "Crash"} => statuses' = NoStatus
       /\ statuses' # statuses =>
              \/ /\ act'.name = "OwnerRemoved"
                 /\ act'.owner # "main"
                 /\ statuses' = [statuses EXCEPT ![act'.owner] = 0]
              \/ /\ act'.name \in {"Stopped", "Crash"}
                 /\ statuses' = NoStatus
              \/ \E e \in out' : /\ e.kind = "answer"
                                 /\ e.op = "status"
                                 /\ statuses' = [statuses EXCEPT ![e.owner] = 1]]_vars

-----------------------------------------------------------------------------
\* MCQueue.cfg's environment. Its three entries let two requests wait at once,
\* which FifoPromotion needs, and it keeps only the events that move the queue:
\* the session's own valid requests, each answer the shell owes once, a
\* disconnect at any stage, and the session's stop and start. MCMcpCall.cfg
\* checks every other fault with two entries.
QueueFocus ==
    /\ act'.name \notin {"OwnerAdded", "OwnerRemoved", "TurnStarted", "TurnEnded", "TurnWaitTimeout", "Crash"}
    /\ act'.name = "Authorized" => act'.decision # "needs_turn"
    /\ act'.name = "Request" => (act'.token \in InUse /\ act'.version = 1)
    /\ act'.name \in IdEvents \ {"ClientGone"} =>
           \E x \in entries : x.id = act'.id /\ <<act'.name, x.stage>> \in Expected
=============================================================================
