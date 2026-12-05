---------------------------- MODULE RestartWait ----------------------------
(***************************************************************************)
(* How the interactive app waits to restart for an upgrade (Ctrl+G) while  *)
(* turns run, and how a second Ctrl+G cancels that wait.                   *)
(*                                                                         *)
(* Resume.tla models one conversation's session log across processes.      *)
(* This model takes one process and checks its main loop against the       *)
(* workers of the agents it asks to stop: main, the other instances, and   *)
(* subagents, each running its own turn on its own thread.                 *)
(*                                                                         *)
(* Ctrl+G with a turn running asks every worker to stop at its next step   *)
(* boundary (WorkerRuntime.requestYield), and a worker asked to stop holds *)
(* its queued work. A turn at its boundary reads the request (quiesce.zig),*)
(* saves its record clean and marks itself yielded (orchestrator.zig       *)
(* yieldTurn), then holds on its worker, checking the request again under  *)
(* the worker's lock (WorkerRuntime.holdForRestart). Each tick the main    *)
(* loop checks the turns (app_upgrade_runtime.zig finishWaitingRestart):   *)
(* once every turn holds or has ended, it releases the held turns          *)
(* (releaseYield), they return, and fx exits for the relaunch once none    *)
(* runs. Until the release, a second Ctrl+G cancels the restart: the       *)
(* requests clear and each held turn goes on with its send. Esc ends a     *)
(* turn wherever it is.                                                    *)
(*                                                                         *)
(* Ctrl+G asks every agent, subagents included. A turn on a provider that  *)
(* cannot stop runs to its end (End), which no fairness forces, and the    *)
(* restart waits for it. The person's ways out are Cancel and Esc.         *)
(*                                                                         *)
(* A parent's turn messages its subagents. The host keeps a message for a *)
(* busy subagent until its next work (host.pending), and opens a worker    *)
(* for a subagent this process has not opened yet, whose turn the main     *)
(* loop starts later (Begin), maybe after Ctrl+G asked. The stop request   *)
(* is one fact that every worker reads, also one that comes to exist after *)
(* the ask (WorkerRuntime.restart_phase); planted defect copied_ask, fx    *)
(* before, copied it into the workers the app listed at the ask. Until a   *)
(* started work's turn begins on its worker, or its failed start's end is  *)
(* saved, its start is in flight, and no exit leaves it behind: the worker *)
(* it reaches refuses it while the restart waits, and its parent hears     *)
(* that cause, or a failure's, not the quit's (NoStartLostAtExit,          *)
(* app_agents_runtime.zig anyStartInFlight); planted defect               *)
(* exit_skips_start, fx before, read only the workers and the hand-offs,   *)
(* and planted defect begun_at_take, fx before, counted the turn begun     *)
(* once the main loop took the start, before the worker took the turn.     *)
(* While the restart waits, no subagent takes a message                    *)
(* (tool_host.zig admitManagedWork). While a message waits, for the        *)
(* subagent on screen too (app_agents_runtime.zig queuedWorkElsewhere),    *)
(* Ctrl+G asks no turn to stop and waits for idle (CtrlGBusy), and neither *)
(* that wait nor the automatic restart exits: the restart would drop the   *)
(* message with the process.                                               *)
(*                                                                         *)
(* Faults turns on the rough world: a turn ends on its own, the record     *)
(* save before the hold fails and the turn goes on, and Esc. Bug plants    *)
(* one defect; each config names the rule that must catch it.              *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Agents,     \* the agents Ctrl+G asks to stop, such as {"main", "inst", "sub"}
    Subagents,  \* the agents that are subagents, a subset of Agents, such as {"sub"}
    Unopened,   \* the subagents with no worker in this process yet, such as {"fresh"}
    Faults,     \* TRUE: turns end, saves fail, and the person presses Esc
    Bug         \* "none", or the name of one planted defect

Bugs == {"none", "stop_at_boundary", "hold_ignores_flag",
         "cancel_while_releasing", "release_early",
         "subagents_not_asked", "cancel_skips_subagents", "auto_ignores_draft",
         "screen_mail_ignored", "admits_during_wait", "queue_skips_wait",
         "ctrlg_no_recheck", "steer_skips_ask", "recheck_skips_unregistered",
         "copied_ask", "exit_skips_start", "begun_at_take"}

ASSUME /\ Subagents \subseteq Agents
       /\ Unopened \subseteq Subagents
       /\ Faults \in BOOLEAN
       /\ Bug \in Bugs

\* What the main loop does about the restart. "waiting" can be cancelled;
\* "releasing" has let the held turns return.
Waits == {"none", "checked", "waiting", "releasing", "exited", "when_idle"}

\* What each agent's turn is doing. "check" has read the stop request at a
\* boundary and saves before it holds; "stopped" returned for the restart.
Sts == {"idle", "run", "check", "held", "stopped"}

VARIABLES
    wait,       \* the restart, as the main loop sees it
    st,         \* each agent's turn
    asked,      \* the stop request each worker reads (WorkerRuntime.restart_phase)
    released,   \* each worker's release (yield_released)
    passed,     \* the agents whose turn went past a step boundary unasked while the restart waited
    draft,      \* whether any composer/stashed draft, deferred session input, paste, image, pending send, or menu/picker holds Idle
    autoStarted, \* whether the automatic idle trigger started the restart
    open,       \* the agents with a worker in this process
    mail,       \* the subagents with a parent's message waiting in the host
    screen,     \* the agent on screen
    inflight,   \* the subagents with a parent's message the host admitted and has not queued yet
    steered,    \* the subagents with a parent's message in their running turn's queue, not read yet
    registered, \* the subagents the app lists (app.child_agents); the host can keep a message before
    starting,   \* the subagents whose work's start is in flight (managed_owner.zig startInFlight): the host started it, its turn has not begun on its worker, and no end of it is saved
    trying      \* the subagents whose start the main loop took (takePosts, startPost) and whose worker has not taken the turn nor the slot saved the start's failed end

vars == <<wait, st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

TypeOK ==
    /\ wait \in Waits
    /\ st \in [Agents -> Sts]
    /\ asked \in [Agents -> BOOLEAN]
    /\ released \in [Agents -> BOOLEAN]
    /\ passed \in SUBSET Agents
    /\ draft \in BOOLEAN
    /\ autoStarted \in BOOLEAN
    /\ open \subseteq Agents
    /\ mail \subseteq Subagents
    /\ screen \in Agents
    /\ inflight \subseteq Subagents
    /\ steered \subseteq Subagents
    /\ registered \subseteq Subagents
    /\ starting \subseteq Subagents
    /\ trying \subseteq Subagents

None == [a \in Agents |-> FALSE]
All  == [a \in Agents |-> TRUE]

Init ==
    /\ wait = "none"
    /\ st = [a \in Agents |-> "idle"]
    /\ asked = None
    /\ released = None
    /\ passed = {}
    /\ draft = FALSE
    /\ autoStarted = FALSE
    /\ open = Agents \ Unopened
    /\ mail = {}
    /\ screen \in Agents
    /\ inflight = {}
    /\ steered = {}
    /\ registered = Subagents \ Unopened
    /\ starting = {}
    /\ trying = {}

-----------------------------------------------------------------------------
(* The agents' workers.                                                    *)

\* A prompt or queued work starts a turn. A worker asked to stop holds it.
Start(a) ==
    /\ wait # "exited" /\ a \in open /\ st[a] = "idle" /\ ~asked[a]
    /\ st' = [st EXCEPT ![a] = "run"]
    /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* A turn that ends leaves a message steered into it and not read for its
\* next turn, which takes it as it takes a waiting message.
LeftOver(a) ==
    /\ steered' = steered \ {a}
    /\ mail' = IF a \in steered THEN mail \cup {a} ELSE mail

\* The turn ends on its own: its answer, or a provider that never stops
\* between steps.
End(a) ==
    /\ Faults /\ st[a] = "run"
    /\ st' = [st EXCEPT ![a] = "idle"]
    /\ LeftOver(a)
    /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, screen, inflight, registered, starting, trying>>

\* The turn reaches a step boundary and reads the stop request there. An
\* asked turn saves its record and checks (Hold). Planted defect
\* stop_at_boundary, fx before the cancel: the turn stops for good at once.
\* An unasked turn goes on past its boundary while the restart waits, which
\* passed records. Every agent is asked while the restart waits, so only the
\* planted defect subagents_not_asked reaches that branch.
Boundary(a) ==
    /\ st[a] = "run" /\ (asked[a] \/ wait \in {"waiting", "releasing"})
    /\ IF asked[a]
       THEN /\ st' = [st EXCEPT ![a] = IF Bug = "stop_at_boundary" THEN "stopped" ELSE "check"]
            /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>
       ELSE /\ passed' = passed \cup {a}
            /\ UNCHANGED <<wait, st, asked, released, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* The clean record and the marker are saved, and the turn holds, unless a
\* cancel cleared the request after the read: then it goes on. Planted
\* defect hold_ignores_flag: it holds without checking again.
Hold(a) ==
    /\ st[a] = "check"
    /\ st' = [st EXCEPT ![a] = IF asked[a] \/ Bug = "hold_ignores_flag" THEN "held" ELSE "run"]
    /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* The clean record does not land: the turn goes on, and its next boundary
\* asks again (request_recovery.zig closeForYield).
SaveFails(a) ==
    /\ Faults /\ st[a] = "check"
    /\ st' = [st EXCEPT ![a] = "run"]
    /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* A released turn returns from its hold: it stops for the restart.
Return(a) ==
    /\ st[a] = "held" /\ released[a]
    /\ st' = [st EXCEPT ![a] = "stopped"]
    /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* Esc twice, or /quit: the turn ends cancelled, wherever it is.
Esc(a) ==
    /\ Faults /\ st[a] \in {"run", "check", "held"}
    /\ st' = [st EXCEPT ![a] = "idle"]
    /\ LeftOver(a)
    /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, screen, inflight, registered, starting, trying>>

\* The person types or clears a draft in the composer while idle, or while a
\* restart put off by a prompt waits for idle.
TypeDraft ==
    /\ wait \in {"none", "when_idle"} /\ ~draft
    /\ draft' = TRUE
    /\ UNCHANGED <<wait, st, asked, released, passed, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

ClearDraft ==
    /\ wait \in {"none", "when_idle"} /\ draft
    /\ draft' = FALSE
    /\ UNCHANGED <<wait, st, asked, released, passed, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* The restart waits: the main loop asked the agents to stop and has not
\* exited or cancelled. The host reads it as main's own stop request.
RestartWaits == wait \in {"waiting", "releasing"}

\* A parent's turn messages subagent s. While the restart waits the host
\* refuses it. Otherwise a subagent with no worker gets one, which reads
\* the stop request as every worker does, and its work starts, whose turn
\* the main loop begins later (Begin); an idle one starts it; a busy one
\* admits it to wait in the host (inflight), and Queue queues it with the
\* lock taken again. Bug admits_during_wait: the host admits it while the
\* restart waits, and the worker it reaches refuses it, so every rule still
\* holds (restart-wait-host-admits.cfg). Planted defect copied_ask: the new
\* worker reads its own copy, which no ask set.
Send(s) ==
    /\ wait # "exited"
    /\ \E p \in Agents \ Subagents : st[p] = "run"
    /\ ~RestartWaits \/ Bug = "admits_during_wait"
    /\ IF s \notin open
       THEN /\ open' = open \cup {s}
            /\ starting' = starting \cup {s}
            /\ asked' = [asked EXCEPT ![s] = RestartWaits /\ Bug # "copied_ask"]
            /\ UNCHANGED <<wait, st, released, passed, draft, autoStarted, mail, screen, inflight, steered, registered, trying>>
       ELSE IF st[s] = "idle" /\ ~asked[s]
       THEN /\ st' = [st EXCEPT ![s] = "run"]
            /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>
       ELSE /\ inflight' = inflight \cup {s}
            /\ UNCHANGED <<wait, st, asked, released, passed, draft, autoStarted, open, mail, screen, steered, registered, starting, trying>>

\* The host queues a message it admitted for a busy subagent, with its lock
\* taken again after admission let it go (tool_host.zig executeManaged,
\* the .feedback arm). It reads the restart once more first: while the
\* restart waits it refuses the message, which its sender hears, so nothing
\* is lost. Planted defect queue_skips_wait: it queues without that read.
Queue(s) ==
    /\ s \in inflight
    /\ inflight' = inflight \ {s}
    /\ IF RestartWaits /\ Bug # "queue_skips_wait"
       THEN UNCHANGED mail
       ELSE mail' = mail \cup {s}
    /\ UNCHANGED <<wait, st, asked, released, passed, draft, autoStarted, open, screen, steered, registered, starting, trying>>

\* The host steers a message it admitted for a busy subagent into that
\* subagent's running turn instead, under the worker's lock
\* (WorkerRuntime.admitActiveSteering, from managed_owner.zig steer), and
\* the turn reads it at its next step boundary. A worker asked to stop
\* refuses it, which its sender hears, so nothing is lost. Planted defect
\* steer_skips_ask: the worker takes it whatever the ask, which was read
\* before, outside its lock.
Steer(s) ==
    /\ s \in inflight /\ st[s] = "run" /\ s \notin steered
    /\ inflight' = inflight \ {s}
    /\ IF asked[s] /\ Bug # "steer_skips_ask"
       THEN UNCHANGED steered
       ELSE steered' = steered \cup {s}
    /\ UNCHANGED <<wait, st, asked, released, passed, draft, autoStarted, open, mail, screen, registered, starting, trying>>

\* A running turn reads the message steered into it at its next step
\* boundary. A turn held for the restart reads none, so the message would
\* end with the process.
TakeSteered(s) ==
    /\ wait # "exited" /\ s \in steered /\ st[s] = "run"
    /\ steered' = steered \ {s}
    /\ UNCHANGED <<wait, st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, registered, starting, trying>>

\* The main loop takes the start of a work the host started, once the app
\* lists its subagent (takePosts, startPost), and sends its parent's message
\* to the subagent's worker. The start is still in flight. Planted defect
\* begun_at_take: the turn counts as begun here, before the worker took it.
Take(s) ==
    /\ wait # "exited" /\ s \in starting \ trying /\ s \in registered
    /\ trying' = trying \cup {s}
    /\ starting' = IF Bug = "begun_at_take" THEN starting \ {s} ELSE starting
    /\ UNCHANGED <<wait, st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered>>

\* The subagent's worker takes the turn: only now has it begun
\* (managed_owner.zig hostedTurnTaken).
Begin(s) ==
    /\ wait # "exited" /\ s \in trying /\ ~asked[s]
    /\ trying' = trying \ {s}
    /\ starting' = starting \ {s}
    /\ st' = [st EXCEPT ![s] = "run"]
    /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered>>

\* The turn does not begin: a worker asked to stop refuses it, or the start
\* fails for another cause, such as a session that does not attach. The
\* slot saves the work's end with that cause, which its parent hears, so
\* nothing is lost.
StartFails(s) ==
    /\ wait # "exited" /\ s \in trying /\ (asked[s] \/ Faults)
    /\ trying' = trying \ {s}
    /\ starting' = starting \ {s}
    /\ UNCHANGED <<wait, st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered>>

\* The app lists a subagent the host opened (bindPost, ensureChild). Until
\* then the host can already keep a message for it.
Register(s) ==
    /\ wait # "exited" /\ s \in open \ registered
    /\ registered' = registered \cup {s}
    /\ UNCHANGED <<wait, st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, starting, trying>>

\* A parent's turn waits for its message call to return, so no turn stops
\* or ends, and fx does not exit, while a message is in flight.
NoMessageInFlight == inflight = {}

\* No started work waits for its turn to begin, which the main loop reads
\* from every host as it reads the workers (app_agents_runtime.zig
\* anyTurnRunning, anyStartInFlight). Planted defect exit_skips_start: it
\* reads only the workers and the hand-offs, so a start whose subagent's
\* worker runs nothing yet is missed.
NoStartInFlight == starting = {} \/ Bug = "exit_skips_start"

\* A waiting message starts its subagent's next work once the subagent is
\* idle. A worker asked to stop holds it.
Deliver(s) ==
    /\ wait # "exited" /\ s \in mail /\ st[s] = "idle" /\ ~asked[s]
    /\ st' = [st EXCEPT ![s] = "run"]
    /\ mail' = mail \ {s}
    /\ UNCHANGED <<wait, asked, released, passed, draft, autoStarted, open, screen, inflight, steered, registered, starting, trying>>

\* The person shows another agent's screen.
Switch(a) ==
    /\ wait # "exited" /\ screen # a
    /\ screen' = a
    /\ UNCHANGED <<wait, st, asked, released, passed, draft, autoStarted, open, mail, inflight, steered, registered, starting, trying>>

\* No message waits that the restart would drop: none in a host, and none
\* steered into a turn and not read yet, for every subagent, listed or not
\* (app_agents_runtime.zig queuedWorkElsewhere). Planted defect
\* screen_mail_ignored: the check skips the subagent on screen. Planted
\* defect recheck_skips_unregistered: it reads only the subagents the app
\* lists.
NoMailWaits ==
    LET read == IF Bug = "recheck_skips_unregistered" THEN registered ELSE Subagents
        waiting == (mail \cup steered) \cap read
    IN IF Bug = "screen_mail_ignored" THEN waiting \subseteq {screen} ELSE waiting = {}

-----------------------------------------------------------------------------
(* The main loop.                                                          *)

\* Ctrl+G with a turn running or a start in flight (anyTurnRunning) and
\* nothing in the way, no waiting message among it. The check and the ask
\* are two steps: a message the host admitted before can queue between them
\* (app_upgrade_runtime.zig applyReadyUpgradeWithDeps, restartBlocked then
\* requestTurnYields).
CtrlG ==
    /\ wait = "none"
    /\ \/ \E a \in Agents : st[a] = "run"
       \/ starting # {}
    /\ NoMailWaits
    /\ wait' = "checked"
    /\ UNCHANGED <<st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* Ctrl+G then asks every open agent to stop, subagents included, and reads
\* the waiting messages again under the host's lock: one that queued since
\* the check takes the ask back, and fx waits for idle. From the ask on, the
\* host refuses every message. The ask is one fact every worker reads, so
\* it reaches a worker the app does not list yet too. Planted defect
\* subagents_not_asked: only the agents that are not subagents are asked.
\* Planted defect copied_ask: only the agents the app lists are asked.
\* Planted defect ctrlg_no_recheck: the restart waits for the turns
\* whatever queued since the check.
CtrlGAsk ==
    /\ wait = "checked"
    /\ IF NoMailWaits \/ Bug = "ctrlg_no_recheck"
       THEN /\ wait' = "waiting"
            /\ asked' = [a \in Agents |->
                            /\ a \in open
                            /\ (Bug # "subagents_not_asked" \/ a \notin Subagents)
                            /\ (Bug # "copied_ask" \/ a \notin Subagents \/ a \in registered)]
       ELSE /\ wait' = "when_idle"
            /\ UNCHANGED asked
    /\ UNCHANGED <<st, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* When fx is idle and an update is ready, fx restarts by itself on the
\* same exit path. Planted defect auto_ignores_draft: the automatic trigger
\* fires even when a draft exists in the composer.
Idle ==
    /\ wait = "none"
    /\ ~draft
    /\ \A a \in Agents : st[a] = "idle"

AutoRestart ==
    /\ wait = "none"
    /\ \A a \in Agents : st[a] = "idle"
    /\ (~draft \/ Bug = "auto_ignores_draft")
    /\ NoMailWaits
    /\ NoMessageInFlight
    /\ NoStartInFlight
    /\ wait' = "exited"
    /\ autoStarted' = TRUE
    /\ UNCHANGED <<st, asked, released, passed, draft, open, mail, screen, inflight, steered, registered, starting, trying>>

\* A tick once every turn holds or has ended: the held turns are released.
\* Planted defect release_early: it releases while a turn still runs.
Release ==
    /\ wait = "waiting"
    /\ NoMessageInFlight
    /\ NoStartInFlight
    /\ \A a \in Agents : st[a] \in {"idle", "held"} \/ Bug = "release_early"
    /\ wait' = "releasing"
    /\ released' = All
    /\ UNCHANGED <<st, asked, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* A tick once no turn runs: fx exits for the relaunch.
Exit ==
    /\ wait = "releasing"
    /\ NoMessageInFlight
    /\ NoStartInFlight
    /\ \A a \in Agents : st[a] \in {"idle", "stopped"}
    /\ wait' = "exited"
    /\ UNCHANGED <<st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* A second Ctrl+G while the restart waits cancels it: the requests clear
\* and each held turn goes on. Planted defect cancel_while_releasing: it
\* also cancels after the release, when a turn may have stopped. Planted
\* defect cancel_skips_subagents: a held subagent is left held.
Cancel ==
    /\ \/ wait = "waiting"
       \/ Bug = "cancel_while_releasing" /\ wait = "releasing"
    /\ wait' = "none"
    /\ asked' = None
    /\ released' = None
    /\ st' = [a \in Agents |->
                 IF st[a] = "held" /\ ~(Bug = "cancel_skips_subagents" /\ a \in Subagents)
                 THEN "run" ELSE st[a]]
    /\ UNCHANGED <<passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* fx has exited.
Done ==
    /\ wait = "exited"
    /\ UNCHANGED vars

\* The person sends a prompt while the restart waits. A pending restart
\* never holds it: it goes out at once, so the requests clear, each held
\* turn goes on, and fx restarts at the next idle moment (Start stays open).
\* Once the release starts, the held turns stopped for the relaunch, so a
\* prompt then stays in the composer until fx restarts
\* (input_submit_runtime.zig submit, app_upgrade_runtime.zig
\* restartWhenIdleForPrompt).
Submit ==
    /\ wait = "waiting"
    /\ wait' = "when_idle"
    /\ asked' = None
    /\ released' = None
    /\ st' = [a \in Agents |-> IF st[a] = "held" THEN "run" ELSE st[a]]
    /\ UNCHANGED <<passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* Planted defect, fx before prompts went out at once: the turns stay asked
\* and held, so the prompt waits behind them. A config plants it with
\* Submit <- SubmitKeepsAsks.
SubmitKeepsAsks ==
    /\ wait = "waiting"
    /\ wait' = "when_idle"
    /\ UNCHANGED <<st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* A tick once no turn runs and no draft holds Idle after a Submit: fx
\* exits for the relaunch. In fx the tick also waits for subagents, open
\* menus, and anything Ctrl+G refuses for, the same rule as AutoRestart
\* (app_upgrade_runtime.zig idleForRestart, nothingWaitsOnPerson), and a
\* waiting message is one of them (queuedWorkElsewhere).
IdleExit ==
    /\ wait = "when_idle"
    /\ ~draft
    /\ \A a \in Agents : st[a] = "idle"
    /\ NoMailWaits
    /\ NoMessageInFlight
    /\ NoStartInFlight
    /\ wait' = "exited"
    /\ UNCHANGED <<st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* Planted defect: fx exits while a turn still runs. A config plants it
\* with IdleExit <- IdleExitEarly.
IdleExitEarly ==
    /\ wait = "when_idle"
    /\ wait' = "exited"
    /\ UNCHANGED <<st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* Ctrl+G while stopping now would lose or cut off work: queued prompts, a
\* draft, a sent prompt, an answer an agent waits for, or an open view. It
\* never refuses: no turn is asked to stop, and fx restarts at the next idle
\* moment (app_upgrade_runtime.zig restartBlocked). Which work is in the way
\* is outside this model, so the action can happen at any time.
CtrlGBusy ==
    /\ wait = "none"
    /\ wait' = "when_idle"
    /\ UNCHANGED <<st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* Planted defect: a busy Ctrl+G still asks the turns to stop, so queued or
\* typed work waits behind held turns. A config plants it with
\* CtrlGBusy <- CtrlGBusyAsks.
CtrlGBusyAsks ==
    /\ wait = "none"
    /\ wait' = "when_idle"
    /\ asked' = All
    /\ UNCHANGED <<st, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

\* Ctrl+G while the restart waits for idle cancels it.
CancelWhenIdle ==
    /\ wait = "when_idle"
    /\ wait' = "none"
    /\ UNCHANGED <<st, asked, released, passed, draft, autoStarted, open, mail, screen, inflight, steered, registered, starting, trying>>

Next ==
    \/ \E a \in Agents :
          \/ Start(a) \/ End(a) \/ Boundary(a) \/ Hold(a) \/ SaveFails(a)
          \/ Return(a) \/ Esc(a) \/ Switch(a)
    \/ \E s \in Subagents : Send(s) \/ Queue(s) \/ Deliver(s) \/ Steer(s) \/ TakeSteered(s) \/ Register(s) \/ Take(s) \/ Begin(s) \/ StartFails(s)
    \/ TypeDraft \/ ClearDraft
    \/ CtrlG \/ CtrlGAsk \/ AutoRestart \/ Release \/ Exit \/ Cancel \/ Done
    \/ Submit \/ IdleExit \/ CancelWhenIdle \/ CtrlGBusy

\* fx's own steps happen, a waiting message's start among them; the
\* person's (Start, Esc, CtrlG, Cancel) and a turn's own end may not.
Fairness ==
    /\ \A a \in Agents : WF_vars(Boundary(a)) /\ SF_vars(Hold(a)) /\ WF_vars(Return(a))
    /\ \A s \in Subagents : WF_vars(Deliver(s)) /\ WF_vars(Queue(s)) /\ WF_vars(TakeSteered(s)) /\ WF_vars(Register(s)) /\ WF_vars(Take(s)) /\ WF_vars(Begin(s)) /\ WF_vars(StartFails(s))
    /\ WF_vars(CtrlGAsk)
    /\ WF_vars(Release) /\ WF_vars(Exit) /\ WF_vars(IdleExit)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Rules.                                                                  *)

\* No turn stops for good while the restart can still be cancelled.
NoStopWhileCancellable ==
    \A a \in Agents : st[a] = "stopped" => wait \in {"releasing", "exited"}

\* No turn goes past a step boundary unasked while the restart waits: a
\* subagent at its boundary holds, as every asked agent does.
NoTurnPassesBoundaryWhileWaiting == passed = {}

\* While the restart waits, every worker reads its stop request: one the
\* app lists, and one that came to exist after the ask.
EveryWorkerAsked == RestartWaits => \A a \in open : asked[a]

\* A turn holds only while a restart waits or is released: a cancel lets
\* it go on.
HeldOnlyWhileRestartWaits ==
    \A a \in Agents : st[a] = "held" => wait \in {"waiting", "releasing"}

\* Once the release starts, the person cannot cancel, so nothing may still
\* run: what is left is only the held turns' return.
NoUncancellableWait ==
    wait = "releasing" => \A a \in Agents : st[a] \in {"idle", "held", "stopped"}

\* fx exits only when every turn has stopped or ended.
ExitOnlyWhenStopped ==
    wait = "exited" => \A a \in Agents : st[a] \in {"idle", "stopped"}

\* An automatic restart never starts while a turn runs or a draft exists.
AutoRestartOnlyWhenIdle ==
    autoStarted => (~draft /\ \A a \in Agents : st[a] \in {"idle", "stopped"})

\* fx never exits while a parent's message waits for a subagent, in its
\* host or steered into its turn: the message lives only in this process.
NoMailLostAtExit == wait = "exited" => mail = {} /\ steered = {}

\* fx never exits while a work its host started waits for its turn to begin
\* or for its failed start's end to be saved: the quit would cancel the
\* start or end it as interrupted, and its parent would hear the quit's cause,
\* not the restart's or the failure's.
NoStartLostAtExit == wait = "exited" => starting = {} /\ trying = {}

\* A waiting restart ends: fx restarts, the person cancels it, or a prompt
\* puts it off until idle.
WaitEnds == (wait = "waiting") ~> (wait \in {"none", "exited", "when_idle"})

\* While the restart waits for idle, nothing holds a turn or its queued
\* work, so the prompt that put it off runs at once.
IdleWaitHoldsNothing ==
    wait = "when_idle" => \A a \in Agents : ~asked[a] /\ st[a] # "held"

\* The restart put off until idle comes once every turn has ended: fx
\* exits, or the person cancels it, starts another turn, or keeps a draft.
IdleWaitEnds ==
    (wait = "when_idle" /\ \A a \in Agents : st[a] = "idle")
        ~> (wait \in {"none", "exited"} \/ draft \/ \E a \in Agents : st[a] # "idle")

=============================================================================
