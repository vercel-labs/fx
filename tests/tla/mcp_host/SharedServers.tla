---- MODULE SharedServers ----
\* fx sessions that share one stdio MCP server through one owner process per
\* profile and build (src/core/mcp_host/owner_core.zig routing, owner.zig the
\* process).
\*
\* Each session in Sessions is one fx process (a terminal or an ACP session)
\* of build Build(x). The owner's socket and lock carry the build
\* (`owner.zig` `names`), so a session finds, starts, and joins only an owner
\* of its own build (OwnerFor), and each build has its own owner, lock, and
\* copy of the server: during an upgrade the old build's sessions keep the old
\* owner and the new build's sessions start their own. Every action after
\* Connect reads the session's own build, which OwnerMatchesBuild says is the
\* build of the owner it joined.
\*
\* A session that needs the shared server finds no owner listening (Probe) and
\* starts one (StartOwner). The owner takes the lock itself as it starts
\* (OwnerTake): the one that finds it free takes it and serves; one that finds
\* it taken exits (OwnerBusy), so a session that starts an owner while the
\* previous one is still exiting, and still holds the lock, gets no second
\* owner. A session connects to the serving owner (Connect), which registers it
\* for the server.
\*
\* The serving owner runs the server once for every session, starts it for the
\* first call that waits (ServerStart), and stops it when it is idle (IdleArm,
\* IdleFire). Each call in Calls belongs to session CallSession(c). While a
\* call is in flight the server may ask a question for it (ServerAsks); the
\* owner shows it to a session (Route), which answers it (AnswerQ), or it is
\* declined or withdrawn. A 2026 question is tied to its call; a 2025 one names
\* no call: it shows only when one session alone has calls in flight. A session
\* may exit at any time (Exit), stop using the server while it stays connected
\* (Unregister), or use it again (Register), and an owner may crash, at most
\* MaxCrash times in all (Crash).
\*
\* With no client and its server stopped, the owner closes its listening
\* socket first (OwnerClose), which also deletes the socket file, and only then
\* releases the lock and exits (OwnerExit). So a waiter that finds the lock
\* taken never finds the socket already gone.
\*
\* What a session shows for the server is its view. The owner tells every
\* connected user each change of the server's phase, and a session that joins
\* or registers again hears where the server is; the session takes each frame
\* in within one publish, so the model sets the view in the owner's step. A
\* session that lost its owner hears it later (lost) and takes the loss in
\* (TakeLoss): its view goes to idle, and if it showed the server
\* ready it joins again on its own (rejoin), with no call. The code keeps the
\* join as its own state (heal) beside the slots that wait for it (rejoin); a
\* session may drop the server while it has no owner (Drop), as a config
\* change or a server handed back to the session does, and then no heal is
\* left. A session finds and joins an owner only when it wants one: a call to
\* make, or a heal. That a
\* joining session's need is answered from the list the owner kept, with no
\* start, is the engine's rule (`tests/tla/mcp/Engine.tla`), not this model's.
\*
\* OneOwner: never two owners of one build serve.
\* OwnerMatchesBuild: a session joins only an owner of its own build.
\* ViewFollowsOwner: a connected user shows the server's phase.
\* NoReadyAfterLoss: a session that lost its owner and took the loss in never
\*   shows the server ready.
\* HealOnlyForRelist: a heal waits only while the session has the server to
\*   list again, so no owner is started for servers it dropped.
\* HealsWithoutCall: a session that lost an owner it showed ready joins an
\*   owner again, with no call, unless it drops the server first.
\* QuestionToCaller: a question shows only in the session whose call it is.
\* IdleEndsNothing: an idle stop ends no session's call ("cut").
\* ExitEndsOwnOnly: a session's exit, or its dropping the server, ends only its
\*   own calls.
\* ServerFollowsSessions: with no session connected, the server stops.
\* ServerFollowsUsers: with no session using the server, it stops, even while
\*   one stays connected to the owner.
\* LostNotRetried: an ended call never goes out again.
\* EveryCallEnds: every call that waits or is in flight ends.
\*
\* One server stands for every key, so the model says nothing about how many
\* keys an owner can hold: `using` and `conn` are per session and a session
\* uses the server or does not. The code frees a key's slot when its last
\* session leaves (`owner_core.zig` `freeSlotIfEmpty`), so the key's next
\* registration is a fresh one; `Register` here already allows exactly that,
\* with no key remembered, so it is the same rule. The model leaves out the
\* bound (a fixed count of keys) rather than the rule.
EXTENDS Naturals, FiniteSets

CONSTANTS Sessions, Calls, CallSession(_), Versions, MaxCrash, Builds, Build(_)

ASSUME \A c \in Calls: CallSession(c) \in Sessions
ASSUME \A x \in Sessions: Build(x) \in Builds

None == "none"
CallStates == {"none", "waiting", "sent", "done"}
Ends == {"none", "answered", "lost", "failed", "cancelled", "cut"}
QStates == {"none", "asked", "shown", "declined", "answered"}

WaitStates == {"none", "waiting", "ready", "eof"}
\* What the session shows while it waits for an owner (`connecting`) is
\* left out: no property reads it.
Views == {"idle", "ready"}

VARIABLES
    version,   \* the shared server's protocol version, fixed
    owners,    \* [Builds -> 0..2]: the build's owner processes, at most 2 while one exits
    lock,      \* [Builds -> {None, "owner"}]: the build's owner lock
    serving,   \* [Builds -> 0..2]: owners listening on the build's socket, 2 without the lock
    saw,       \* [Sessions -> BOOLEAN]: it looked and found no owner
    wait,      \* [Sessions -> {"none", "waiting", "ready", "eof"}]: pipe wait to spawned owner
    conn,      \* [Sessions -> BOOLEAN]: connected to an owner
    connBuild, \* [Sessions -> Builds \cup {None}]: the build of the owner it joined
    using,     \* [Sessions -> BOOLEAN]: holds the server, so it may call it
    alive,     \* [Sessions -> BOOLEAN]
    phase,     \* [Builds -> {"idle", "ready"}]: the build's copy of the server
    call,      \* [Calls -> CallStates]
    ended,     \* [Calls -> Ends]
    ended_by,  \* [Calls -> Sessions \cup {None}]: the session that ended it
    armed,     \* [Builds -> Sessions \cup {None}]: whose quiet armed the build's idle timer
    q,         \* the servers' one question
    qFor,      \* the call a server asks it for, 0 for none
    qTo,       \* the session it shows in, or None
    crashes,   \* owner crashes so far, of every build
    view,      \* [Sessions -> Views]: what the session shows for the server
    lost,      \* [Sessions -> BOOLEAN]: its owner went away and it has not taken that in
    rejoin,    \* [Sessions -> BOOLEAN]: it has the server to list again after a loss
    heal       \* [Sessions -> BOOLEAN]: it joins an owner again on its own, with no call

vars == <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

SessionsOf(b) == {x \in Sessions: Build(x) = b}
CallsOf(b) == {c \in Calls: Build(CallSession(c)) = b}
\* The owners a session can reach: the socket's name carries the build.
OwnerFor(x) == {Build(x)}

InFlight(c) == call[c] \in {"waiting", "sent"}
SentCalls == {c \in Calls: call[c] = "sent"}
QuietFor(x) == \A c \in Calls: CallSession(c) = x => ~InFlight(c)
QuietOn(b) == \A x \in SessionsOf(b): QuietFor(x)
NoClientsOf(b) == \A x \in SessionsOf(b): ~conn[x]
NoUsersOf(b) == \A x \in SessionsOf(b): ~using[x]

\* It wants an owner: a call it has not made yet, or a heal after a loss.
Wants(x) == heal[x] \/ \E c \in Calls: CallSession(c) = x /\ call[c] = "none"

\* Every connected user of build b's server hears the server's new phase p.
Tell(b, p) == [y \in Sessions |-> IF Build(y) = b /\ conn[y] /\ using[y] THEN p ELSE view[y]]

\* A session that joins, or registers again, hears where the server is.
JoinView(x, p) == [view EXCEPT ![x] = p]

TypeOK ==
    /\ version \in Versions
    /\ owners \in [Builds -> 0..2]
    /\ lock \in [Builds -> {None, "owner"}]
    /\ serving \in [Builds -> 0..2]
    /\ saw \in [Sessions -> BOOLEAN]
    /\ wait \in [Sessions -> WaitStates]
    /\ conn \in [Sessions -> BOOLEAN]
    /\ connBuild \in [Sessions -> Builds \cup {None}]
    /\ using \in [Sessions -> BOOLEAN]
    /\ alive \in [Sessions -> BOOLEAN]
    /\ phase \in [Builds -> {"idle", "ready"}]
    /\ call \in [Calls -> CallStates]
    /\ ended \in [Calls -> Ends]
    /\ ended_by \in [Calls -> Sessions \cup {None}]
    /\ armed \in [Builds -> Sessions \cup {None}]
    /\ q \in QStates
    /\ qFor \in Calls \cup {0}
    /\ qTo \in Sessions \cup {None}
    /\ crashes \in 0..MaxCrash
    /\ view \in [Sessions -> Views]
    /\ lost \in [Sessions -> BOOLEAN]
    /\ rejoin \in [Sessions -> BOOLEAN]
    /\ heal \in [Sessions -> BOOLEAN]

Init ==
    /\ version \in Versions
    /\ owners = [b \in Builds |-> 0]
    /\ lock = [b \in Builds |-> None]
    /\ serving = [b \in Builds |-> 0]
    /\ saw = [x \in Sessions |-> FALSE]
    /\ wait = [x \in Sessions |-> "none"]
    /\ conn = [x \in Sessions |-> FALSE]
    /\ connBuild = [x \in Sessions |-> None]
    /\ using = [x \in Sessions |-> FALSE]
    /\ alive = [x \in Sessions |-> TRUE]
    /\ phase = [b \in Builds |-> "idle"]
    /\ call = [c \in Calls |-> "none"]
    /\ ended = [c \in Calls |-> "none"]
    /\ ended_by = [c \in Calls |-> None]
    /\ armed = [b \in Builds |-> None]
    /\ q = "none"
    /\ qFor = 0
    /\ qTo = None
    /\ crashes = 0
    /\ view = [x \in Sessions |-> "idle"]
    /\ lost = [x \in Sessions |-> FALSE]
    /\ rejoin = [x \in Sessions |-> FALSE]
    /\ heal = [x \in Sessions |-> FALSE]

\* ---- Finding and starting the owner ----

Probe(x) ==
    /\ alive[x] /\ Wants(x) /\ ~conn[x] /\ ~saw[x] /\ wait[x] = "none" /\ serving[Build(x)] = 0
    /\ saw' = [saw EXCEPT ![x] = TRUE]
    /\ UNCHANGED <<version, owners, lock, serving, wait, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* It found none a moment ago, so it starts one of its build with a ready
\* pipe. Two processes may overlap while the first is still exiting.
StartOwner(x) ==
    LET b == Build(x) IN
    /\ alive[x] /\ saw[x] /\ wait[x] = "none"
    /\ owners[b] < 2
    /\ owners' = [owners EXCEPT ![b] = @ + 1]
    /\ saw' = [saw EXCEPT ![x] = FALSE]
    /\ wait' = [wait EXCEPT ![x] = "waiting"]
    /\ UNCHANGED <<version, lock, serving, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* The owner takes its build's lock itself as its first step. The one that
\* finds it free takes it, listens, and signals ready on its pipe; the lock is
\* free only when nobody of the build serves.
OwnerTake(b) ==
    /\ owners[b] >= 1 /\ lock[b] = None
    /\ lock' = [lock EXCEPT ![b] = "owner"]
    /\ serving' = [serving EXCEPT ![b] = @ + 1]
    /\ IF \E x \in SessionsOf(b): wait[x] = "waiting"
       THEN \E x \in SessionsOf(b): wait[x] = "waiting" /\ wait' = [wait EXCEPT ![x] = "ready"]
       ELSE UNCHANGED wait
    /\ UNCHANGED <<version, owners, saw, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* A second process, started while the first still held the lock, exits, giving
\* EOF on its pipe.
OwnerBusy(b) ==
    /\ owners[b] = 2 /\ lock[b] # None
    /\ owners' = [owners EXCEPT ![b] = @ - 1]
    /\ IF \E x \in SessionsOf(b): wait[x] = "waiting"
       THEN \E x \in SessionsOf(b): wait[x] = "waiting" /\ wait' = [wait EXCEPT ![x] = "eof"]
       ELSE UNCHANGED wait
    /\ UNCHANGED <<version, lock, serving, saw, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* A session whose spawned owner exited sees EOF on its pipe and stops waiting.
WaitEof(x) ==
    /\ alive[x] /\ wait[x] = "eof"
    /\ wait' = [wait EXCEPT ![x] = "none"]
    /\ UNCHANGED <<version, owners, lock, serving, saw, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* It registers the server as it connects: registration is lazy in fx, but no
\* call can go out before it, so the two steps collapse.
Connect(x) ==
    /\ alive[x] /\ Wants(x) /\ ~conn[x] /\ ~lost[x]
    /\ \E b \in OwnerFor(x):
          /\ serving[b] >= 1
          /\ connBuild' = [connBuild EXCEPT ![x] = b]
    /\ conn' = [conn EXCEPT ![x] = TRUE]
    /\ using' = [using EXCEPT ![x] = TRUE]
    /\ saw' = [saw EXCEPT ![x] = FALSE]
    /\ wait' = [wait EXCEPT ![x] = "none"]
    /\ view' = JoinView(x, phase[Build(x)])
    /\ rejoin' = [rejoin EXCEPT ![x] = FALSE]
    /\ heal' = [heal EXCEPT ![x] = FALSE]
    /\ UNCHANGED <<version, owners, lock, serving, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, lost>>

\* It takes the server up again after dropping it, as re-adding a removed or
\* changed config does. The owner starts the server at the first call that
\* waits.
Register(x) ==
    /\ alive[x] /\ conn[x] /\ ~using[x] /\ serving[Build(x)] >= 1
    /\ using' = [using EXCEPT ![x] = TRUE]
    /\ view' = JoinView(x, phase[Build(x)])
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, lost, rejoin, heal>>

\* ---- Calls ----

\* The session's own permission check came first; the owner takes the call.
Ask(c) ==
    LET x == CallSession(c)
        b == Build(x) IN
    /\ alive[x] /\ conn[x] /\ using[x] /\ serving[b] >= 1 /\ call[c] = "none"
    /\ call' = [call EXCEPT ![c] = IF phase[b] = "ready" THEN "sent" ELSE "waiting"]
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* The first waiting call starts the build's server; once ready, every
\* waiting call of the build goes out.
ServerStart(b) ==
    /\ serving[b] >= 1 /\ phase[b] = "idle" /\ \E c \in CallsOf(b): call[c] = "waiting"
    /\ phase' = [phase EXCEPT ![b] = "ready"]
    /\ call' = [c \in Calls |-> IF c \in CallsOf(b) /\ call[c] = "waiting" THEN "sent" ELSE call[c]]
    /\ view' = Tell(b, "ready")
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, ended, ended_by, armed, q, qFor, qTo, crashes, lost, rejoin, heal>>

\* A call waiting on its question answers only once the question is over.
Answer(c) ==
    /\ call[c] = "sent"
    /\ ~(qFor = c /\ q \in {"asked", "shown"})
    /\ call' = [call EXCEPT ![c] = "done"]
    /\ ended' = [ended EXCEPT ![c] = "answered"]
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* ---- Questions ----

ServerAsks(c) ==
    /\ q = "none" /\ call[c] = "sent"
    /\ q' = "asked"
    /\ qFor' = c
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, qTo, crashes, view, lost, rejoin, heal>>

\* A 2026 question names its call, so it shows in that call's session. A
\* 2025 one names none: the owner shows it only when one session alone has
\* calls in flight on the server, and declines it otherwise, as fx answers a
\* question no call can take today.
Route ==
    /\ q = "asked" /\ call[qFor] = "sent"
    /\ LET callers == {CallSession(d): d \in SentCalls \cap CallsOf(Build(CallSession(qFor)))} IN
       IF version = "2026"
       THEN /\ q' = "shown"
            /\ qTo' = CallSession(qFor)
       ELSE IF Cardinality(callers) = 1
       THEN /\ q' = "shown"
            /\ qTo' = CHOOSE x \in callers: TRUE
       ELSE /\ q' = "declined"
            /\ qTo' = None
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, qFor, crashes, view, lost, rejoin, heal>>

AnswerQ ==
    /\ q = "shown" /\ alive[qTo]
    /\ q' = "answered"
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* The call it was for ended, or the session it showed in left or dropped the
\* server.
Withdraw ==
    /\ q \in {"asked", "shown"}
    /\ call[qFor] = "done" \/ (q = "shown" /\ (~alive[qTo] \/ ~using[qTo]))
    /\ q' = "declined"
    /\ qTo' = None
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, qFor, crashes, view, lost, rejoin, heal>>

\* ---- The idle timer, in the owner ----

\* A session's last call ended. The owner counts every session's calls on
\* the server, as one engine slot holds them all: only when none is in
\* flight does the timer arm.
IdleArm(x) ==
    LET b == Build(x) IN
    /\ serving[b] >= 1 /\ phase[b] = "ready" /\ armed[b] = None /\ conn[x] /\ QuietOn(b)
    /\ armed' = [armed EXCEPT ![b] = x]
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, call, ended, ended_by, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* It fires; the server stops only if no session's call is in flight now.
\* Were it to stop, the calls in flight would go with the process.
IdleFire(b) ==
    /\ armed[b] # None
    /\ armed' = [armed EXCEPT ![b] = None]
    /\ IF phase[b] = "ready" /\ QuietOn(b)
       THEN /\ phase' = [phase EXCEPT ![b] = "idle"]
            /\ call' = [c \in Calls |-> IF c \in CallsOf(b) /\ call[c] = "sent" THEN "done" ELSE call[c]]
            /\ ended' = [c \in Calls |-> IF c \in CallsOf(b) /\ call[c] = "sent" THEN "cut" ELSE ended[c]]
            /\ view' = Tell(b, "idle")
       ELSE UNCHANGED <<phase, call, ended, view>>
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, ended_by, q, qFor, qTo, crashes, lost, rejoin, heal>>

\* No session uses the server: the owner stops it now, with the normal stop,
\* so no server outlives its last user. The idle timer is for a server a
\* session still holds but does not use.
StopWithoutUsers(b) ==
    /\ serving[b] >= 1 /\ phase[b] = "ready" /\ NoUsersOf(b)
    /\ phase' = [phase EXCEPT ![b] = "idle"]
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, call, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* ---- Leaving and failing ----

\* The session drops the server, as a config change that removes or changes
\* its entry does. Its calls there end as cancelled, its question there is
\* withdrawn, and the server stops when no other session uses it. Its
\* connection stays: the owner is still the one for the next server.
Unregister(x) ==
    LET b == Build(x) IN
    /\ alive[x] /\ conn[x] /\ using[x]
    /\ LET last == \A y \in SessionsOf(b) \ {x}: ~using[y] IN
       /\ using' = [using EXCEPT ![x] = FALSE]
       /\ call' = [c \in Calls |-> IF CallSession(c) = x /\ InFlight(c) THEN "done" ELSE call[c]]
       /\ ended' = [c \in Calls |-> IF CallSession(c) = x /\ InFlight(c) THEN "cancelled" ELSE ended[c]]
       /\ ended_by' = [c \in Calls |-> IF CallSession(c) = x /\ InFlight(c) THEN x ELSE ended_by[c]]
       /\ phase' = IF last THEN [phase EXCEPT ![b] = "idle"] ELSE phase
       /\ armed' = IF last THEN [armed EXCEPT ![b] = None] ELSE armed
       \* The session keeps no slot for a server it dropped.
       /\ view' = [view EXCEPT ![x] = "idle"]
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, alive, q, qFor, qTo, crashes, lost, rejoin, heal>>

\* The owner ends the session's own calls: they were cancelled. A session
\* whose leaving leaves nobody using the server also stops it, in the same
\* step, so no server outlives its last user.
Exit(x) ==
    LET b == Build(x) IN
    /\ alive[x]
    /\ LET last == \A y \in SessionsOf(b) \ {x}: ~using[y] IN
       /\ alive' = [alive EXCEPT ![x] = FALSE]
       /\ conn' = [conn EXCEPT ![x] = FALSE]
       /\ connBuild' = [connBuild EXCEPT ![x] = None]
       /\ using' = [using EXCEPT ![x] = FALSE]
       /\ saw' = [saw EXCEPT ![x] = FALSE]
       /\ wait' = [wait EXCEPT ![x] = "none"]
       /\ call' = [c \in Calls |-> IF CallSession(c) = x /\ InFlight(c) THEN "done" ELSE call[c]]
       /\ ended' = [c \in Calls |-> IF CallSession(c) = x /\ InFlight(c) THEN "cancelled" ELSE ended[c]]
       /\ ended_by' = [c \in Calls |-> IF CallSession(c) = x /\ InFlight(c) THEN x ELSE ended_by[c]]
       /\ phase' = IF last THEN [phase EXCEPT ![b] = "idle"] ELSE phase
       /\ armed' = IF last THEN [armed EXCEPT ![b] = None] ELSE armed
       /\ lost' = [lost EXCEPT ![x] = FALSE]
       /\ rejoin' = [rejoin EXCEPT ![x] = FALSE]
       /\ heal' = [heal EXCEPT ![x] = FALSE]
       /\ view' = [view EXCEPT ![x] = "idle"]
    /\ UNCHANGED <<version, owners, lock, serving, q, qFor, qTo, crashes>>

\* An owner of build b dies. The exit reaper stops the server; calls in
\* flight may have run and end lost, waiting ones never went out and end
\* failed; none is sent again. The lock goes with the process.
Crash(b) ==
    /\ owners[b] >= 1 /\ crashes < MaxCrash
    /\ crashes' = crashes + 1
    /\ owners' = [owners EXCEPT ![b] = @ - 1]
    /\ IF lock[b] = "owner"
       THEN /\ serving' = [serving EXCEPT ![b] = 0]
            /\ lock' = [lock EXCEPT ![b] = None]
            /\ wait' = [x \in Sessions |-> IF Build(x) = b /\ wait[x] = "ready" THEN "eof" ELSE wait[x]]
       ELSE /\ UNCHANGED <<serving, lock>>
            /\ IF \E x \in SessionsOf(b): wait[x] = "waiting"
               THEN \E x \in SessionsOf(b): wait[x] = "waiting" /\ wait' = [wait EXCEPT ![x] = "eof"]
               ELSE UNCHANGED wait
    /\ conn' = [x \in Sessions |-> IF Build(x) = b THEN FALSE ELSE conn[x]]
    /\ connBuild' = [x \in Sessions |-> IF Build(x) = b THEN None ELSE connBuild[x]]
    /\ using' = [x \in Sessions |-> IF Build(x) = b THEN FALSE ELSE using[x]]
    /\ phase' = [phase EXCEPT ![b] = "idle"]
    /\ call' = [c \in Calls |-> IF c \in CallsOf(b) /\ InFlight(c) THEN "done" ELSE call[c]]
    /\ ended' = [c \in Calls |-> IF c \notin CallsOf(b) THEN ended[c]
                                 ELSE IF call[c] = "sent" THEN "lost"
                                 ELSE IF call[c] = "waiting" THEN "failed" ELSE ended[c]]
    /\ armed' = [armed EXCEPT ![b] = None]
    \* Each connected session of the build hears the close later.
    /\ lost' = [y \in Sessions |-> IF Build(y) = b /\ conn[y] THEN TRUE ELSE lost[y]]
    /\ UNCHANGED <<version, saw, alive, ended_by, q, qFor, qTo, view, rejoin, heal>>

\* No client and its server stopped: the owner closes its listening socket,
\* and with it the socket file, but still holds the lock.
OwnerClose(b) ==
    /\ serving[b] >= 1 /\ phase[b] = "idle" /\ NoClientsOf(b)
    /\ serving' = [serving EXCEPT ![b] = @ - 1]
    /\ wait' = [x \in Sessions |-> IF Build(x) = b /\ wait[x] = "ready" THEN "eof" ELSE wait[x]]
    /\ armed' = [armed EXCEPT ![b] = None]
    /\ UNCHANGED <<version, owners, lock, saw, conn, connBuild, using, alive, phase, call, ended, ended_by, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* Only now does it release the lock and exit. An owner that never took the
\* lock has nothing to release: it takes it (OwnerTake) or exits busy.
OwnerExit(b) ==
    /\ owners[b] >= 1 /\ serving[b] = 0 /\ lock[b] = "owner"
    /\ owners' = [owners EXCEPT ![b] = @ - 1]
    /\ lock' = [lock EXCEPT ![b] = None]
    \* A session that waits on a newer owner's pipe waits on: that one stays.
    /\ wait' = IF owners[b] = 1
               THEN [x \in Sessions |-> IF Build(x) = b /\ wait[x] = "waiting" THEN "eof" ELSE wait[x]]
               ELSE wait
    /\ UNCHANGED <<version, serving, saw, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost, rejoin, heal>>

\* ---- What the session shows ----

\* The session takes in the loss of its owner: the server shows idle, and a
\* session that showed it ready joins again on its own.
TakeLoss(x) ==
    /\ alive[x] /\ lost[x]
    /\ view' = [view EXCEPT ![x] = "idle"]
    /\ rejoin' = [rejoin EXCEPT ![x] = (view[x] = "ready")]
    /\ heal' = [heal EXCEPT ![x] = (view[x] = "ready")]
    /\ lost' = [lost EXCEPT ![x] = FALSE]
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes>>

\* With no owner, the session drops the server it was to list again: a config
\* change removes the entry, or a call the heal could not serve hands the
\* server to the session (`shared_servers.zig` `refuseToSession`, `remove`).
\* A join already under way ends first: the code takes a connect's outcome
\* before it looks at the heal again (`driveConnect`), and either outcome
\* leaves no heal for a dropped server.
Drop(x) ==
    /\ alive[x] /\ ~conn[x] /\ rejoin[x] /\ wait[x] = "none" /\ ~saw[x]
    /\ rejoin' = [rejoin EXCEPT ![x] = FALSE]
    \* No server is left to list again, so no heal waits.
    /\ heal' = [heal EXCEPT ![x] = FALSE]
    /\ UNCHANGED <<version, owners, lock, serving, saw, wait, conn, connBuild, using, alive, phase, call, ended, ended_by, armed, q, qFor, qTo, crashes, view, lost>>

Next ==
    \/ \E x \in Sessions: Probe(x) \/ StartOwner(x) \/ WaitEof(x) \/ Connect(x) \/ Register(x) \/ Unregister(x) \/ IdleArm(x) \/ Exit(x)
    \/ \E x \in Sessions: TakeLoss(x) \/ Drop(x)
    \/ \E c \in Calls: Ask(c) \/ Answer(c) \/ ServerAsks(c)
    \/ \E b \in Builds: OwnerTake(b) \/ OwnerBusy(b) \/ ServerStart(b) \/ IdleFire(b) \/ StopWithoutUsers(b) \/ Crash(b) \/ OwnerClose(b) \/ OwnerExit(b)
    \/ Route \/ AnswerQ \/ Withdraw

Fairness ==
    /\ \A x \in Sessions: WF_vars(Probe(x)) /\ WF_vars(StartOwner(x)) /\ WF_vars(WaitEof(x))
    \* A new owner waits `exit_grace_ms` for its first client (`owner.zig`),
    \* so a session that keeps finding one serving does connect.
    /\ \A x \in Sessions: SF_vars(Connect(x))
    /\ \A x \in Sessions: WF_vars(TakeLoss(x))
    /\ \A b \in Builds: WF_vars(OwnerTake(b)) /\ WF_vars(OwnerBusy(b)) /\ WF_vars(OwnerExit(b))
                         /\ WF_vars(ServerStart(b)) /\ WF_vars(StopWithoutUsers(b))
    /\ WF_vars(Route) /\ WF_vars(AnswerQ) /\ WF_vars(Withdraw)
    /\ \A c \in Calls: WF_vars(Answer(c))

Spec == Init /\ [][Next]_vars /\ Fairness

\* Calls 1 and 3 belong to session "a", call 2 to "b".
TwoSessions(c) == IF c = 2 THEN "b" ELSE "a"

\* Every session runs the one build.
OneBuild(x) == CHOOSE b \in Builds: TRUE

\* Session "a" runs build "b1" and "b" runs "b2", as during an upgrade.
TwoBuilds(x) == IF x = "a" THEN "b1" ELSE "b2"

\* ---- Invariants ----

OneOwner == \A b \in Builds: serving[b] <= 1

\* The socket's name carries the build, so a session never joins an owner
\* that runs another build's code.
OwnerMatchesBuild == \A x \in Sessions: conn[x] => connBuild[x] = Build(x)

QuestionToCaller == q = "shown" => qTo = CallSession(qFor)

IdleEndsNothing == \A c \in Calls: ended[c] # "cut"

\* Two things end a call cancelled: its session exits, or its session drops
\* the server. Both end only the calls of the session that does it.
ExitEndsOwnOnly == \A c \in Calls: ended[c] = "cancelled" => ended_by[c] = CallSession(c)

ReadyMeansServing == \A x \in Sessions: wait[x] = "ready" => serving[Build(x)] >= 1

ViewFollowsOwner == \A x \in Sessions: alive[x] /\ conn[x] /\ using[x] => view[x] = phase[Build(x)]

NoReadyAfterLoss == \A x \in Sessions: alive[x] /\ ~conn[x] /\ ~lost[x] => view[x] # "ready"

HealOnlyForRelist == \A x \in Sessions: heal[x] => rejoin[x]

\* ---- Properties ----

WaitEnds == \A x \in Sessions: wait[x] \in {"waiting", "ready", "eof"} ~> wait[x] = "none"

LostNotRetried == [][\A c \in Calls: call[c] = "done" => call'[c] = "done"]_vars

EveryCallEnds == \A c \in Calls: InFlight(c) ~> call[c] = "done"

\* A session that drops the server first (Drop) has nothing left to join for.
HealsWithoutCall == \A x \in Sessions: (alive[x] /\ rejoin[x]) ~> (conn[x] \/ ~alive[x] \/ ~rejoin[x])

\* A server never outlives its last session: with no session of its build
\* connected, its process stops (or no owner of the build serves at all).
ServerFollowsSessions == \A b \in Builds: NoClientsOf(b) ~> (phase[b] = "idle" \/ serving[b] = 0)

\* Nor its last user: a session that dropped the server and stays connected
\* does not keep it running.
ServerFollowsUsers == \A b \in Builds: NoUsersOf(b) ~> (phase[b] = "idle" \/ serving[b] = 0)
====
