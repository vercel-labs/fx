------------------------------- MODULE MainMail -------------------------------
(***************************************************************************)
(* How a subagent's report or message reaches main, and what `wait` says   *)
(* about it.                                                               *)
(*                                                                         *)
(* Main's queue holds subagents' mail and the user's messages: text        *)
(* (Texts) and image or `$skill` prompts (Images). Each boundary of the    *)
(* running turn takes the messages at the head of the queue, in order, up  *)
(* to the first that cannot join, an image (`takeSteeringBoundaryIntoInner`*)
(* and `joiningPrefixLocked` in src/core/agent/worker_runtime.zig). It     *)
(* takes them only when the worker knows that turn                         *)
(* (`WorkerRuntime.beginDirectProcessing`, which `fx ask` calls around     *)
(* each turn in `runAskTurn`, src/core/cli/cli_ask.zig; the app's worker   *)
(* loop marks its own turns) and the turn has not closed at its final      *)
(* boundary. No stamp set as a message comes decides where it goes. When   *)
(* the head is an image sent during the turn, the boundary ends the turn   *)
(* for it, so it runs next (`handOffHeadLocked`, the hand-off); one sent   *)
(* before the turn began waits behind it, and so does all behind it. A     *)
(* final boundary that finds nothing closes the turn. When the turn        *)
(* finishes, what is left waits for the next turn (`finishProcessing`),    *)
(* and the host starts one turn for the oldest waiting message (the loop   *)
(* after `runAskTurn`; `runReportTurns` in src/acp/prompt.zig). ACP never  *)
(* marks its turns, so its mail always waits: Joins = FALSE.               *)
(*                                                                         *)
(* `wait` (`Runtime.waitForMail` in src/core/subagent/tool_host.zig) wakes *)
(* on any waiting mail. It says the mail follows only when some of it      *)
(* joined the running turn, and otherwise that it starts the next turn.    *)
(* It can also return at once, before it looks at mail: while the user's   *)
(* latest message in the turn has no visible answer, it asks the model to  *)
(* answer first, until the model takes a step after that return            *)
(* (`userAnswerOwed`). That return takes no mail and says neither, so this *)
(* model leaves it out; the inline tests in tool_host.zig pin it.          *)
(*                                                                         *)
(* Rules:                                                                  *)
(*   JoinsOpenTurn  where turns take mail, mail posted while main's turn   *)
(*                  is open, with nothing older waiting, reaches main in   *)
(*                  that turn, unless the turn ends early (Abort)          *)
(*   EachOnce       main reads each piece of mail once                     *)
(*   NoneLost       once no turn runs and nothing waits, main has read     *)
(*                  every piece of mail posted                             *)
(*   InOrder        main reads mail in the order it was posted             *)
(*   WaitHonest     wait says it follows only when main reads some of     *)
(*                  that mail in the same turn, and that it starts the     *)
(*                  next turn only when main reads none of it there        *)
(*   PromptBoundary a boundary of a turn the worker knows, which the turn  *)
(*                  goes on from, never leaves a message at the head of    *)
(*                  the queue that it could take, or an image sent during  *)
(*                  the turn that it could end the turn for                *)
(*   HandOffNext    after a hand-off ends a turn for a prompt, the next    *)
(*                  turn starts with that prompt                           *)
(*                                                                         *)
(* fx before this design stamped each message as it came: the turn it     *)
(* joined, or a later one (`PromptDelivery`). Three faults followed, each  *)
(* a planted bug here (StampBugs): a turn took nothing while any message   *)
(* stamped for a later turn waited, so mail and text behind it waited for  *)
(* the rest of the turn (`older_mail_gate`); an empty reply's check closed *)
(* the turn and then sent the nudge in it, so what came next waited too    *)
(* (`close_then_nudge`); and an image named itself the next turn as it     *)
(* came, while the boundary that ended the turn for it took none of the    *)
(* mail ahead of it, so that mail started the next turn instead            *)
(* (`handoff_stale`).                                                      *)
(*                                                                         *)
(* Where the host commits a finished turn in a step of its own (the app:   *)
(* the worker pushes the turn's finish, and the main loop commits it to    *)
(* the session a pass later; `Commits`), mail that missed the turn must    *)
(* not start the next one first. A turn that starts first writes its first *)
(* piece into the log while the finished turn is still open, which         *)
(* supersedes both. The worker counts the finishes it pushed and the loop  *)
(* has not acknowledged (`owed`; `commit_gate`,                            *)
(* `acknowledgeFinishCommitted` and `acknowledgeFinishDropped` in          *)
(* worker_runtime.zig; the loop acknowledges a finish it drops unsaved, as *)
(* a cancel or a session switch does, as it does one it commits), holds    *)
(* that mail                                                               *)
(* while the count is above zero, and gives up after a limit               *)
(* (`commit_gate_limit_ms`). A stop of the worker also ends the hold; the  *)
(* model has no stop, as it has no close of the agent.                     *)
(*   CommitBeforeNextTurn  a turn never starts while an acknowledgement is *)
(*                  owed, unless the gate gave up on it                    *)
(*   GateNeverStuck the gate never waits for an acknowledgement that is    *)
(*                  not coming: it owes no more than commits remain        *)
(*                                                                         *)
(* The gate holds no compaction. A running turn's compaction goes to the   *)
(* main loop through the same queue as each finish, behind every finish    *)
(* pushed before it, and the loop saves what it takes in order (`Compact`, *)
(* `SaveCompaction`). So the session's `commitCompaction` always finds the *)
(* earlier turn's end in the log; saved first, the earlier turn's late end *)
(* would follow the summary that covers it, and a reload would show that   *)
(* turn twice (`tests/tla/session/HistoryReadBack.tla` LateCommit).        *)
(* Where the turn saves its compaction on its own stack (Cooperative, the  *)
(* browser terminal), no queue orders it, so the save waits until no      *)
(* finish waits, running the host's pulse meanwhile. Paced text can hold   *)
(* a finish's commit there; the loop reveals it between work items, and   *)
(* while the save waits on the turn's stack only the pulse can (Reveal).  *)
(*   CommitBeforeCompaction  a compaction is saved only after every finish *)
(*                  pushed before it is committed                          *)
(*   PacerAdvances  a held save ends: the pulse reveals the paced text     *)
(*                  that holds the commit (liveness, with fair steps)      *)
(*                                                                         *)
(* The browser terminal's turn also saves its pieces on its own stack: a   *)
(* checkpoint of the running turn (`saveJsHostTurnPiece` in                *)
(* src/core/app/app_session_runtime.zig). It runs the commit gate as the   *)
(* app does (`processNextCooperativePrompt` in                             *)
(* src/core/app/app_process_runtime.zig), with the same limit, so a turn   *)
(* starts before an earlier finish's commit only once the gate gave up     *)
(* (Expire). The piece save (`WorkerRuntime.holdTurnPiece`) then holds as  *)
(* the compaction's does, through the same pulse                           *)
(* (`WorkerRuntime.holdSaveForFinishesLocked`): saved first, the earlier   *)
(* turn's late commit would clear the newer turn's checkpoint.             *)
(*   PieceAfterCommit  a piece of a running turn is saved only after every *)
(*                  finish pushed before it is committed                   *)
(*                                                                         *)
(* Where the host hands a subagent's mail to its main loop before the      *)
(* worker's queue (the app: `postDelivery` appends to the hand-off list on *)
(* the subagent's thread, and the main loop's `deliverReports` posts it a  *)
(* pass later and only then takes it off the list; `Handoff`), the worker  *)
(* cannot see mail in that gap. A reply that ends with no text and the     *)
(* finish reason `other` (`EmptyReply`) is followed by the worker's check  *)
(* for mail, which takes what joined or closes the turn and sends a nudge  *)
(* (`Decide`). The check first asks the host whether mail waits in the     *)
(* hand-off (`wait_for_handoff_mail`), and if so waits on the worker's     *)
(* condition for it, at most MaxWait ticks (`Tick`, `GiveUp`); a stop or   *)
(* cancel ends the wait at once (`Abort`). So does an image that waits     *)
(* ahead of any new mail: none can join the turn, so the wait is read from *)
(* the worker's state and needs no signal that is still to come, even when *)
(* the mail is posted just before the wait. The check that sends the nudge *)
(* keeps the turn open, since the turn goes on with the nudge; the check   *)
(* after a second empty reply, which ends the turn as failed, closes it    *)
(* and waits for no mail.                                                  *)
(*   NoNudgeWithMail  a nudge never goes out while mail waits in the       *)
(*                  hand-off, unless the wait gave up on it or a message   *)
(*                  ahead keeps that mail out of the turn                  *)
(*   WaitBounded    the worker never waits longer than MaxWait ticks       *)
(*   NoPointlessWait  the worker never waits while a message ahead keeps   *)
(*                  mail out of the turn                                   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  Mail,      \* the reports and messages subagents post to main
  Texts,     \* the user's text messages, which join a running turn
  Images,    \* the user's image or `$skill` prompts, which never join one
  MaxTurns,  \* how many turns main may run
  Joins,     \* TRUE where turns take mail (the app, fx ask); FALSE in ACP
  Commits,   \* TRUE where the host commits a finished turn in a later step (the app)
  Cooperative, \* TRUE where the turn saves its compaction on its own stack (the browser terminal)
  Handoff,   \* TRUE where mail waits in the host's hand-off before the worker's queue (the app)
  HangUps,   \* TRUE where the terminal may hang up while a tool question asks it (fx ask's subagent host)
  Bug        \* "none" is the design; the others are fx before it or planted

Bugs == {"none",
         "today",               \* fx ask before: no turn is marked, wait always says it follows
         "wait_always_follows", \* wait says it follows whatever the mail does
         "lost_at_finish",      \* a finished turn drops the mail left for it
         "close_with_mail",     \* a final boundary closes the turn with joined mail unread
         "no_gate",            \* the next turn starts without waiting for the commit
         "stuck_gate",         \* a commit leaves the gate's count as it was
         "drop_unacknowledged",\* a finish the loop drops unsaved leaves the gate's count as it was
         "nudge_blind",        \* an empty reply's check ignores mail in the hand-off (fx before the wait)
         "unbounded_wait",     \* the worker waits for mail in the hand-off with no bound
         "wait_behind",        \* the worker keeps waiting for mail that older work keeps out of the turn
         "hangup_next_turn",   \* the loop starts the next turn after the terminal hung up
         "compact_first",      \* the loop saves a compaction before an earlier finish's commit
         "publish_at_once",    \* the browser terminal saves a compaction with a finish still waiting
         "pulse_no_tick",      \* the browser terminal's pulse reveals no paced text while a save waits
         "cooperative_no_gate",\* the browser terminal starts the next turn without the commit gate
         "piece_at_once",      \* the browser terminal saves a turn's piece with a finish still waiting
         "older_mail_gate",    \* fx before: a turn takes nothing while a message stamped for a later turn waits
         "close_then_nudge",   \* fx before: an empty reply's check closes the turn, then the nudge goes on in it
         "handoff_stale"}      \* fx before: an image names itself next as it comes; its boundary takes nothing ahead

ASSUME /\ Bug \in Bugs
       /\ Mail \cap (Texts \cup Images) = {}
       /\ Texts \cap Images = {}
       /\ Joins \in BOOLEAN
       /\ Commits \in BOOLEAN
       /\ Cooperative \in BOOLEAN
       /\ Handoff \in BOOLEAN
       /\ MaxTurns \in Nat \ {0}
       /\ HangUps \in BOOLEAN

VARIABLES
  turn,     \* main's running turn, 0 between turns
  turns,    \* how many turns have started
  open,     \* the running turn still takes mail: no final boundary closed it
  marked,   \* the worker knows the running turn
  queue,    \* waiting messages: a sequence of [m |-> message, t |-> the turn fx before stamped
            \*   it as joining, or 0 (the trace's `delivery`), s |-> the turn running as it came, or 0]
  posted,   \* the mail posted so far, in order
  readIn,   \* mail -> the turn main read it in, 0 while unread
  order,    \* the mail main read, in the order it read it
  due,      \* mail -> the turn it must reach main in, or 0 (JoinsOpenTurn)
  aborted,  \* turns that ended early
  waits,    \* wait's answers: [t |-> turn, mail |-> what waited, said |-> "follows" | "next"]
  twice,    \* main read some mail a second time
  uncommitted, \* finished turns the main loop has not committed yet
  owed,     \* finishes the worker counts as not acknowledged: what holds the next turn
  early,    \* a turn started while the worker still counted an unacknowledged finish
  hand      \* the hand-off: [list |-> mail the host queued and the loop has not posted,
            \*   empty |-> an empty reply's step has ended and the worker decides,
            \*   waited |-> ticks the worker has waited for the list, gaveUp |-> the bound passed,
            \*   pointless |-> the worker waited while older work kept mail out of the turn,
            \*   nudges |-> the nudges sent: [t |-> turn, listed |-> mail then in the list, gaveUp |-> ...,
            \*   behind |-> older work kept that mail out of the turn]]

\* 0 while the terminal is open; else the turns main had when a tool question found it gone.
VARIABLE hung

\* A turn closed by an empty reply's check that still goes on with the nudge,
\* which only `close_then_nudge` reaches.
VARIABLE closedRunning
\* A boundary of a known turn that went on left a message it could act on (PromptBoundary).
VARIABLE missed
\* The prompt the last hand-off ended a turn for, "none" when no hand-off waits.
VARIABLE handedTo
\* A turn after a hand-off started with another prompt (HandOffNext).
VARIABLE wrongNext

\* The main loop's queue of what the worker handed it to save, oldest first:
\* [q |-> "finish" and "compact" entries, compacting |-> the worker waits for
\* its compaction's save, early |-> a compaction was saved while an earlier
\* finish was still to commit, paced |-> paced text holds the next commit,
\* only where the turn saves its compaction on its own stack, saving |-> the
\* turn waits to save a piece on its own stack, pieceEarly |-> a piece was
\* saved while an earlier finish was still to commit].
VARIABLE loop

vars == <<turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand, hung, loop,
          closedRunning, missed, handedTo, wrongNext>>
promptVars == <<closedRunning, missed, handedTo, wrongNext>>
commitVars == <<uncommitted, owed, early>>

Range(s) == {s[i] : i \in DOMAIN s}

\* Where the turn saves its compaction on its own stack, a finished turn can
\* leave paced text whose boundary holds its commit: the drain stops before
\* the finish (`workerBridgeDrainAssistantText` in
\* src/core/app/app_callbacks.zig). Elsewhere the model leaves it out.
PacedChoices == IF Cooperative THEN BOOLEAN ELSE {FALSE}
Mails(s) == [i \in DOMAIN s |-> s[i].m]
Items == Mail \cup Texts \cup Images
Joinable(x) == x \notin Images
StampBugs == {"older_mail_gate", "close_then_nudge", "handoff_stale"}
\* Every waiting message can join a running turn: no image waits.
AllJoinable == \A i \in DOMAIN queue : Joinable(queue[i].m)
\* How many messages at the head of the queue can join (`joiningPrefixLocked`).
PrefixLen ==
  IF AllJoinable THEN Len(queue)
  ELSE (CHOOSE i \in DOMAIN queue : ~Joinable(queue[i].m) /\ \A j \in 1..(i - 1) : Joinable(queue[j].m)) - 1
\* fx before: nothing stamped for a later turn waits (`olderMailWaitsLocked`).
NothingOlderStamped == \A i \in DOMAIN queue : queue[i].t = turn
\* Nothing waits that keeps a new message out of the running turn.
NothingOlder == IF Bug \in StampBugs THEN NothingOlderStamped ELSE AllJoinable
\* What the running turn's next boundary takes: the joining messages at the
\* head; fx before, the messages stamped for the turn, and with
\* `older_mail_gate` none while any other waits.
Joined ==
  IF Bug \in StampBugs
  THEN IF Bug = "older_mail_gate" /\ ~NothingOlderStamped THEN <<>> ELSE SelectSeq(queue, LAMBDA e : e.t = turn)
  ELSE IF marked /\ open THEN SubSeq(queue, 1, PrefixLen) ELSE <<>>
Rest ==
  IF Bug \in StampBugs THEN SelectSeq(queue, LAMBDA e : e.t # turn)
  ELSE SubSeq(queue, Len(Joined) + 1, Len(queue))
\* The next boundary ends the turn for the image at the head, sent during it.
HandOffReady ==
  /\ turn # 0 /\ marked /\ open
  /\ Joined = <<>>
  /\ queue # <<>>
  /\ Head(queue).m \in Images
  /\ Head(queue).s = turn
\* The head of the queue is one a boundary of the running turn acts on.
HeadActs == queue # <<>> /\ (Joinable(Head(queue).m) \/ Head(queue).s = turn)
Marks == Joins /\ Bug # "today"
\* The bound on the worker's wait for mail in the hand-off, in ticks
\* (`handoff_mail_wait_ms` in src/core/agent/runtime/orchestrator.zig).
MaxWait == 2
Index(s, x) == CHOOSE i \in DOMAIN s : s[i] = x

\* Main reads the mail `ms`, in order, in turn `t`.
Read(ms, t) ==
  /\ readIn' = [m \in Items |-> IF m \in Range(ms) THEN t ELSE readIn[m]]
  /\ twice' = (twice \/ \E i \in DOMAIN ms : readIn[ms[i]] # 0)
  /\ order' = order \o ms

Init ==
  /\ turn = 0
  /\ turns = 0
  /\ open = FALSE
  /\ marked = FALSE
  /\ queue = <<>>
  /\ posted = <<>>
  /\ readIn = [m \in Items |-> 0]
  /\ order = <<>>
  /\ due = [m \in Items |-> 0]
  /\ aborted = {}
  /\ waits = {}
  /\ twice = FALSE
  /\ uncommitted = 0
  /\ owed = 0
  /\ early = FALSE
  /\ hand = [list |-> <<>>, empty |-> FALSE, waited |-> 0, gaveUp |-> FALSE, pointless |-> FALSE, nudges |-> {}, nudged |-> FALSE]
  /\ hung = 0
  /\ closedRunning = FALSE
  /\ missed = FALSE
  /\ handedTo = "none"
  /\ wrongNext = FALSE
  /\ loop = [q |-> <<>>, compacting |-> FALSE, early |-> FALSE, paced |-> FALSE,
            saving |-> FALSE, pieceEarly |-> FALSE]

\* The user's prompt starts main's first turn.
UserTurn ==
  /\ turns = 0
  /\ turn' = 1
  /\ turns' = 1
  /\ open' = TRUE
  /\ marked' = Marks
  /\ UNCHANGED <<loop, hung, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand, promptVars>>

\* Mail `m` reaches main's queue (`postMailWith`), joining the running turn
\* when it can.
Arrive(m) ==
  /\ LET joins == turn # 0 /\ marked /\ open /\ NothingOlder /\ Joinable(m)
     IN queue' = Append(queue, [m |-> m, t |-> IF joins THEN turn ELSE 0, s |-> turn])
  /\ due' = [due EXCEPT ![m] = IF Joins /\ turn # 0 /\ open /\ NothingOlder /\ Joinable(m) THEN turn ELSE 0]
  /\ posted' = Append(posted, m)

\* A subagent posts mail to main. Subagents exist once main's first turn
\* has started one.
Post(m) ==
  /\ ~Handoff
  /\ turns > 0
  /\ m \notin Range(posted)
  /\ Arrive(m)
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, readIn, order, aborted, waits, twice, uncommitted, owed, early, hand, promptVars>>

\* The user sends a text or an image prompt while main runs. With
\* `handoff_stale`, an image sent during an open turn names itself the next
\* turn as it comes, as fx before did.
Type(x) ==
  /\ turns > 0
  /\ x \in Texts \cup Images
  /\ x \notin Range(posted)
  /\ Arrive(x)
  /\ handedTo' = IF Bug = "handoff_stale" /\ x \in Images /\ turn # 0 /\ marked /\ open /\ handedTo = "none"
                 THEN x ELSE handedTo
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, readIn, order, aborted, waits, twice, uncommitted, owed, early, hand,
                 closedRunning, missed, wrongNext>>

\* A boundary of the running turn takes the messages that join it. With
\* `handoff_stale`, a turn an image named itself next for takes none.
Take ==
  /\ turn # 0
  /\ open
  /\ ~hand.empty
  /\ Joined # <<>>
  /\ ~(Bug = "handoff_stale" /\ handedTo # "none")
  /\ queue' = Rest
  /\ Read(Mails(Joined), turn)
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, posted, due, aborted, waits, uncommitted, owed, early, hand, promptVars>>

\* A boundary that finds the image sent during the turn at the head ends the
\* turn for it, and the image starts the next turn (`handOffHeadLocked`).
\* With `handoff_stale`, the image named itself as it came, and the
\* boundary ends the turn with the messages ahead of it still waiting.
HandOff ==
  /\ turn # 0
  /\ open
  /\ ~hand.empty
  /\ \/ /\ Bug # "handoff_stale"
        /\ HandOffReady
        /\ handedTo' = Head(queue).m
     \/ /\ Bug = "handoff_stale"
        /\ handedTo # "none"
        /\ UNCHANGED handedTo
  /\ open' = FALSE
  /\ UNCHANGED <<loop, hung, turn, turns, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand,
                 closedRunning, missed, wrongNext>>

\* A boundary that the turn goes on from and that takes nothing, such as a
\* step's start. It marks the run when it leaves a message it could take,
\* or an image it could end the turn for, at the head of the queue of a turn
\* the worker knows. A closed turn that goes on with the nudge
\* (`close_then_nudge`) takes nothing at the nudge's reply, which ends it.
Step ==
  /\ turn # 0
  /\ open \/ closedRunning
  /\ ~hand.empty
  /\ Joined = <<>> \/ ~open
  /\ ~HandOffReady
  /\ ~(Bug = "handoff_stale" /\ handedTo # "none" /\ open)
  /\ missed' = (missed \/ (marked /\ HeadActs))
  /\ closedRunning' = FALSE
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand,
                 handedTo, wrongNext>>

\* A final boundary that finds nothing to take closes the turn.
Close ==
  /\ turn # 0
  /\ open
  /\ ~hand.empty
  /\ ~HandOffReady
  /\ Joined = <<>> \/ Bug = "close_with_mail"
  /\ open' = FALSE
  /\ UNCHANGED <<loop, hung, turn, turns, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand, promptVars>>

\* The turn ends early, as a failed or cancelled request ends it. A stop,
\* a shutdown, or a cancel also ends a wait for mail at once.
Abort ==
  /\ turn # 0
  /\ open \/ closedRunning
  /\ open' = FALSE
  /\ closedRunning' = FALSE
  /\ aborted' = aborted \cup {turn}
  /\ hand' = [hand EXCEPT !.empty = FALSE, !.waited = 0, !.gaveUp = FALSE]
  /\ UNCHANGED <<loop, hung, turn, turns, marked, queue, posted, readIn, order, due, waits, twice, uncommitted, owed, early,
                 missed, handedTo, wrongNext>>

\* The turn finishes; what is left waits for the next turn. The planted bug
\* `lost_at_finish` drops the mail stamped as joining it.
Finish ==
  /\ turn # 0
  /\ ~open
  /\ ~closedRunning
  /\ ~loop.compacting
  /\ ~loop.saving
  /\ queue' = IF Bug = "lost_at_finish" THEN SelectSeq(queue, LAMBDA e : e.t # turn)
              ELSE [i \in DOMAIN queue |->
                      IF queue[i].t = turn THEN [queue[i] EXCEPT !.t = 0] ELSE queue[i]]
  /\ turn' = 0
  /\ marked' = FALSE
  /\ uncommitted' = uncommitted + (IF Commits THEN 1 ELSE 0)
  /\ owed' = owed + (IF Commits THEN 1 ELSE 0)
  /\ \E p \in PacedChoices :
       loop' = IF Commits THEN [loop EXCEPT !.q = Append(@, "finish"), !.paced = @ \/ p] ELSE loop
  /\ UNCHANGED <<hung, turns, open, posted, readIn, order, due, aborted, waits, twice, early, hand, promptVars>>

\* A tool question finds the terminal gone (`askTerminalMcpQuestion` marks it, and
\* the mail loop in src/core/cli/cli_ask.zig ends the ask with 129 before it
\* starts another turn). The mark records the turns main had then.
HangUp ==
  /\ HangUps
  /\ turns > 0
  /\ hung = 0
  /\ hung' = turns
  /\ UNCHANGED <<loop, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand, promptVars>>

\* Between turns, the oldest waiting mail starts main's next turn.
NextTurn ==
  /\ turn = 0
  /\ turns > 0
  /\ turns < MaxTurns
  /\ queue # <<>>
  /\ (owed = 0 \/ Bug = "no_gate" \/ (Cooperative /\ Bug = "cooperative_no_gate"))
  /\ (hung = 0 \/ Bug = "hangup_next_turn")
  /\ early' = (early \/ owed > 0)
  /\ turn' = turns + 1
  /\ turns' = turns + 1
  /\ open' = TRUE
  /\ marked' = Marks
  /\ queue' = Tail(queue)
  /\ Read(<<Head(queue).m>>, turns + 1)
  /\ wrongNext' = (wrongNext \/ (handedTo # "none" /\ Head(queue).m # handedTo))
  /\ handedTo' = "none"
  /\ hand' = [hand EXCEPT !.nudged = FALSE]
  /\ UNCHANGED <<loop, hung, posted, due, aborted, waits, uncommitted, owed, closedRunning, missed>>

\* `wait` wakes on waiting mail and says whether it follows. Its return
\* that asks the model to answer the user first takes no mail, so it is
\* not an action here (see the header).
Wait ==
  /\ turn # 0
  /\ open
  /\ ~hand.empty
  /\ queue # <<>>
  /\ LET said == IF Bug \in {"today", "wait_always_follows"} \/ Joined # <<>>
                 THEN "follows" ELSE "next"
     IN waits' = waits \cup {[t |-> turn, mail |-> Range(Mails(queue)), said |-> said]}
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, twice, uncommitted, owed, early, hand, promptVars>>

\* The main loop commits a finished turn to the session and acknowledges it
\* (`appendFinishedPrompt`), whether the commit worked or failed. An
\* acknowledgement for a finish the gate gave up on counts for nothing.
Commit ==
  /\ uncommitted > 0
  /\ Head(loop.q) = "finish"
  /\ ~loop.paced
  /\ uncommitted' = uncommitted - 1
  /\ owed' = IF Bug = "stuck_gate" \/ owed = 0 THEN owed ELSE owed - 1
  /\ loop' = [loop EXCEPT !.q = Tail(@)]
  /\ UNCHANGED <<hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, early, hand, promptVars>>

\* The main loop drops a finished turn without committing it, as a cancel or a
\* session switch drops the one the pacer held, or a drain that cannot save
\* drops what is left (`acknowledgeFinishDropped`). Nothing will commit it, so
\* the drop is acknowledged as a commit is.
Drop ==
  /\ uncommitted > 0
  /\ Head(loop.q) = "finish"
  /\ uncommitted' = uncommitted - 1
  /\ owed' = IF Bug = "drop_unacknowledged" \/ owed = 0 THEN owed ELSE owed - 1
  /\ loop' = [loop EXCEPT !.q = Tail(@)]
  /\ UNCHANGED <<hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, early, hand, promptVars>>

\* The limit passes with the commit still owed: the gate forgets it and lets
\* the mail start the next turn, as before the gate (`commit_gate_expired`).
Expire ==
  /\ owed > 0
  /\ owed' = 0
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, early, hand, promptVars>>

\* The host queues a subagent's mail in its hand-off (`postDelivery`), on the
\* subagent's thread. Only the main loop posts it to the worker.
Queue(m) ==
  /\ Handoff
  /\ turns > 0
  /\ m \notin Range(posted) \cup Range(hand.list)
  /\ hand' = [hand EXCEPT !.list = Append(@, m)]
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, promptVars>>

\* The main loop posts the oldest mail in the hand-off to the worker's queue
\* (`deliverReports`), and only then takes it off the list.
Deliver ==
  /\ Handoff
  /\ hand.list # <<>>
  /\ Arrive(Head(hand.list))
  /\ hand' = [hand EXCEPT !.list = Tail(@)]
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, readIn, order, aborted, waits, twice, uncommitted, owed, early, promptVars>>

\* The turn's step ends with an empty reply, the finish reason `other` and no
\* text or tool call. The worker now decides between waiting for mail,
\* taking it, and the nudge.
EmptyReply ==
  /\ Handoff
  /\ turn # 0
  /\ open
  /\ ~hand.empty
  /\ hand' = [hand EXCEPT !.empty = TRUE]
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, promptVars>>

\* The worker waits on its condition for the mail in the hand-off, and a tick
\* of the bound passes. A wait ends when mail joins the turn, which signals
\* that condition, and when older work keeps mail out of the turn, which the
\* worker reads from its state.
Tick ==
  /\ hand.empty
  /\ open
  /\ ~hand.nudged
  /\ hand.list # <<>>
  /\ Joined = <<>>
  /\ (NothingOlder \/ Bug = "wait_behind")
  /\ ~hand.gaveUp
  /\ (hand.waited < MaxWait \/ Bug = "unbounded_wait")
  /\ hand' = [hand EXCEPT !.waited = @ + 1, !.pointless = @ \/ ~NothingOlder]
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, promptVars>>

\* The bound passes with the mail still in the hand-off: the wait ends, and
\* the worker logs that the mail did not land in time.
GiveUp ==
  /\ Bug # "unbounded_wait"
  /\ hand.empty
  /\ open
  /\ ~hand.nudged
  /\ hand.list # <<>>
  /\ Joined = <<>>
  /\ (NothingOlder \/ Bug = "wait_behind")
  /\ ~hand.gaveUp
  /\ hand.waited = MaxWait
  /\ hand' = [hand EXCEPT !.gaveUp = TRUE]
  /\ UNCHANGED <<loop, hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, promptVars>>

\* The worker's check as the empty reply's step ends, once it waits for
\* nothing more (`takeSteeringBoundaryIntoInner`): it takes the messages
\* that join, which replace the nudge, or sends the nudge. The turn goes on
\* with the nudge, so that check keeps it open (`.model`); fx before closed
\* it all the same (`close_then_nudge`). After a second empty reply the turn
\* ends as failed, and the check closes it (`.finalizing`). It waits for
\* nothing more when the list is empty, mail joined, the bound passed, the
\* nudge went out already, or a message ahead keeps new mail out of the turn.
Decide ==
  /\ hand.empty
  /\ turn # 0
  /\ open
  /\ \/ hand.list = <<>>
     \/ Joined # <<>>
     \/ hand.gaveUp
     \/ hand.nudged
     \/ (~NothingOlder /\ Bug # "wait_behind")
     \/ Bug = "nudge_blind"
  /\ \/ /\ Joined # <<>>
        /\ queue' = Rest
        /\ Read(Mails(Joined), turn)
        /\ hand' = [hand EXCEPT !.empty = FALSE, !.waited = 0, !.gaveUp = FALSE]
        /\ UNCHANGED <<open, closedRunning>>
     \/ /\ Joined = <<>>
        /\ ~hand.nudged
        /\ open' = (Bug # "close_then_nudge")
        /\ closedRunning' = (Bug = "close_then_nudge")
        /\ hand' = [hand EXCEPT !.empty = FALSE, !.waited = 0, !.gaveUp = FALSE, !.nudged = TRUE,
                     !.nudges = @ \cup {[t |-> turn, listed |-> Range(hand.list), gaveUp |-> hand.gaveUp, behind |-> ~NothingOlder]}]
        /\ UNCHANGED <<hung, queue, readIn, order, twice>>
     \/ /\ Joined = <<>>
        /\ hand.nudged
        /\ open' = FALSE
        /\ hand' = [hand EXCEPT !.empty = FALSE, !.waited = 0, !.gaveUp = FALSE]
        /\ UNCHANGED <<hung, queue, readIn, order, twice, closedRunning>>
  /\ UNCHANGED <<loop, hung, turn, turns, marked, posted, due, aborted, waits, uncommitted, owed, early, missed, handedTo, wrongNext>>

\* The running turn compacts its history. Where the host commits a finished
\* turn in a later step, the worker hands the compaction to the main loop
\* through the same queue as each finish (`commitContextCompaction`,
\* `awaitHistoryPublicationLocked` in src/core/agent/worker_runtime.zig),
\* behind every finish it pushed before, and waits until the loop saved it;
\* the turn does not finish meanwhile. Where the host commits as a turn
\* finishes, the compaction is saved at once on the turn's own thread, after
\* every earlier commit, so this model leaves it out.
Compact ==
  /\ Commits
  /\ turn # 0
  /\ open
  /\ ~loop.compacting
  /\ ~loop.saving
  /\ loop' = [loop EXCEPT !.q = IF Cooperative THEN @ ELSE Append(@, "compact"), !.compacting = TRUE]
  /\ UNCHANGED <<hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand, promptVars>>

\* The main loop saves the compaction (`resolveContextCompaction`,
\* src/core/app/app_worker_runtime.zig) once it reaches it in the queue: a
\* drain that stops gives its events back ahead of newer ones
\* (`event_queue.giveBack`), so every earlier finish is committed first. The
\* planted bug "compact_first" saves it while an earlier finish still waits.
\* Where the turn saves it on its own stack (Cooperative, the browser
\* terminal), no queue orders it: the save runs the host's pulse, which
\* commits what waits, until no finish waits
\* (`WorkerRuntime.publishContextCompaction`). The planted bug
\* "publish_at_once", the browser terminal before that hold, saves it at once.
SaveCompaction ==
  /\ loop.compacting
  /\ IF Cooperative
     THEN LET waiting == "finish" \in Range(loop.q)
          IN /\ (~waiting \/ Bug = "publish_at_once")
             /\ loop' = [loop EXCEPT !.compacting = FALSE, !.early = @ \/ waiting]
     ELSE LET c == CHOOSE i \in DOMAIN loop.q : loop.q[i] = "compact"
          IN /\ (c = 1 \/ Bug = "compact_first")
             /\ loop' = [loop EXCEPT !.q = SubSeq(@, 1, c - 1) \o SubSeq(@, c + 1, Len(@)),
                                      !.compacting = FALSE,
                                      !.early = @ \/ c > 1]
  /\ UNCHANGED <<hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand, promptVars>>

\* The browser terminal's running turn saves a piece of itself on its own
\* stack (`saveJsHostTurnPiece`), as it does after each step. The turn waits
\* for the save, and does not finish meanwhile.
TurnPiece ==
  /\ Commits
  /\ Cooperative
  /\ turn # 0
  /\ open
  /\ ~loop.compacting
  /\ ~loop.saving
  /\ loop' = [loop EXCEPT !.saving = TRUE]
  /\ UNCHANGED <<hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand, promptVars>>

\* The piece is saved once no finish waits: the save runs the host's pulse,
\* which commits what waits, as the compaction's save does
\* (`WorkerRuntime.holdTurnPiece`). A finish still waits only after the
\* gate gave up on its commit (Expire). The planted bug "piece_at_once", the
\* browser terminal before that hold, saves it at once.
SavePiece ==
  /\ loop.saving
  /\ LET waiting == "finish" \in Range(loop.q)
     IN /\ (~waiting \/ Bug = "piece_at_once")
        /\ loop' = [loop EXCEPT !.saving = FALSE, !.pieceEarly = @ \/ waiting]
  /\ UNCHANGED <<hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand, promptVars>>

\* The pacer reveals the paced text, and the boundary ends. The loop does it
\* between work items; while a save waits on the turn's stack, only the
\* host's pulse can (`pulseWorkerEvents` in src/main.zig). The planted bug
\* "pulse_no_tick", the browser terminal before that, reveals none there.
Reveal ==
  /\ loop.paced
  /\ (~(loop.compacting \/ loop.saving) \/ Bug /= "pulse_no_tick")
  /\ loop' = [loop EXCEPT !.paced = FALSE]
  /\ UNCHANGED <<hung, turn, turns, open, marked, queue, posted, readIn, order, due, aborted, waits, twice, uncommitted, owed, early, hand, promptVars>>

Next ==
  \/ UserTurn
  \/ \E m \in Mail : Post(m)
  \/ \E x \in Texts \cup Images : Type(x)
  \/ HandOff
  \/ Step
  \/ \E m \in Mail : Queue(m)
  \/ Deliver
  \/ EmptyReply
  \/ Tick
  \/ GiveUp
  \/ Decide
  \/ Take
  \/ Close
  \/ Abort
  \/ Finish
  \/ NextTurn
  \/ Wait
  \/ Commit
  \/ Drop
  \/ Expire
  \/ HangUp
  \/ Compact
  \/ SaveCompaction
  \/ Reveal
  \/ TurnPiece
  \/ SavePiece

Spec == Init /\ [][Next]_vars

\* The host's steps come round: the pacer reveals, the loop or the pulse
\* commits, and a save that may go ahead does.
FairSpec == Spec /\ WF_vars(Reveal) /\ WF_vars(Commit) /\ WF_vars(SaveCompaction) /\ WF_vars(SavePiece)

TypeOK ==
  /\ turn \in 0..MaxTurns
  /\ turns \in 0..MaxTurns
  /\ open \in BOOLEAN
  /\ marked \in BOOLEAN
  /\ \A i \in DOMAIN queue : queue[i].m \in Items /\ queue[i].t \in 0..MaxTurns /\ queue[i].s \in 0..MaxTurns
  /\ Range(posted) \subseteq Items
  /\ readIn \in [Items -> 0..MaxTurns]
  /\ due \in [Items -> 0..MaxTurns]
  /\ twice \in BOOLEAN
  /\ uncommitted \in 0..MaxTurns
  /\ owed \in 0..MaxTurns
  /\ early \in BOOLEAN
  /\ hung \in 0..MaxTurns
  /\ Range(hand.list) \subseteq Mail
  /\ hand.empty \in BOOLEAN
  /\ hand.waited \in 0..(MaxWait + 1)
  /\ hand.gaveUp \in BOOLEAN
  /\ hand.pointless \in BOOLEAN
  /\ hand.nudged \in BOOLEAN
  /\ closedRunning \in BOOLEAN
  /\ missed \in BOOLEAN
  /\ handedTo \in Images \cup {"none"}
  /\ wrongNext \in BOOLEAN
  /\ \A n \in hand.nudges : n.t \in 0..MaxTurns /\ n.listed \subseteq Mail /\ n.gaveUp \in BOOLEAN /\ n.behind \in BOOLEAN
  /\ Range(loop.q) \subseteq {"finish", "compact"}
  /\ loop.compacting \in BOOLEAN
  /\ loop.early \in BOOLEAN
  /\ loop.paced \in BOOLEAN
  /\ loop.saving \in BOOLEAN
  /\ loop.pieceEarly \in BOOLEAN

JoinsOpenTurn ==
  \A m \in Items :
    (due[m] # 0 /\ due[m] \notin aborted /\ (readIn[m] # 0 \/ turn # due[m]))
      => readIn[m] = due[m]

EachOnce == ~twice

NoneLost ==
  (turn = 0 /\ queue = <<>>) => \A i \in DOMAIN posted : readIn[posted[i]] # 0

InOrder ==
  \A i, j \in DOMAIN order :
    i < j => Index(posted, order[i]) < Index(posted, order[j])

WaitHonest ==
  \A w \in waits :
    w.t \notin aborted =>
      /\ (w.said = "follows" /\ turn # w.t) => \E m \in w.mail : readIn[m] = w.t
      /\ w.said = "next" => \A m \in w.mail : readIn[m] # w.t

CommitBeforeNextTurn == ~early

GateNeverStuck == owed <= uncommitted

\* A compaction is saved only after every finish the worker pushed before it
\* is committed, so `commitCompaction` finds the earlier turn's end in the
\* log (`tests/tla/session/HistoryReadBack.tla` LiveIsReload, LateCommit).
CommitBeforeCompaction == ~loop.early

\* A turn's piece is saved only after every finish the worker pushed before
\* it is committed, so the late commit of an earlier turn never clears the
\* newer turn's checkpoint.
PieceAfterCommit == ~loop.pieceEarly

\* A save that waits for a finish's commit, a compaction's or a piece's,
\* ends: the paced text that holds the commit is revealed while it waits, so
\* the commit lands and the save goes ahead, with no stop needed.
PacerAdvances == (loop.compacting \/ loop.saving) ~> ~(loop.compacting \/ loop.saving)

NoNudgeWithMail == \A n \in hand.nudges : n.listed = {} \/ n.gaveUp \/ n.behind

WaitBounded == hand.waited <= MaxWait

NoPointlessWait == ~hand.pointless

\* A boundary of a turn the worker knows, which the turn goes on from, takes
\* the message at the head of the queue, or ends the turn for an image sent
\* during it; only an image sent before the turn waits there
\* (`src/core/agent/worker_runtime.zig` "queue placement delivers each
\* message once and in order on fuzzed sequences").
PromptBoundary == ~missed

\* After a hand-off ends a turn for a prompt, the next turn starts with that
\* prompt (`handOffPromptTurnId`).
HandOffNext == ~wrongNext

\* Once a tool question finds the terminal gone, main starts no turn
\* (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
NoTurnAfterHangUp == hung # 0 => turns = hung

=============================================================================
