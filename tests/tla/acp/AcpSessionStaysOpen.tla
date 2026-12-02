---- MODULE AcpSessionStaysOpen ----
(*
A session that stays open after its first client leaves. Design B of this model
is built in src/acp/: the session's members are kept in join order, and the first
of them is the main client. Designs A and current are kept for comparison. The
rules it checks are the rules of four
sections of src/protocol/spec/sh-fx.md, as the change extends them: "Following
a session", "Steering and queued prompts" (with "Stopping and withdrawing"),
"Permission requests", and "Keeping turns after a disconnect".

One session, three clients: O opens it, and O's connection is the stdio
connection, so O's input end is the process's stdin end. J1 and J2 are
leader-socket clients. Each client may join, leave (session/close, or its
input ends), send a prompt, cancel the running turn, answer the turn's
permission request, or set the mode. The turn asks for permission. The process
may crash, and it exits once stdin has ended and nothing is left to serve.

Designs, selected by the constant Design:
- "current": the session belongs to O's connection, as src/acp/server.zig did
  before design B (closeSession and closeAllSessions). O's leave closes the session for
  every client. The followers stay listed until they leave, and their requests
  get -32002 meanwhile. A leaving follower's waiting input is withdrawn, as
  src/acp/server.zig does today.
- "A": hand-off. The owner pointer moves to the oldest remaining member when
  the owner leaves, and is cleared when no member is left. A turn asks the
  current owner each time.
- "B", built: process-owned members in join order. The main is the first member, and
  each request asks the first member at that moment.

Rules the model checks, in plain words:
- Leaving while another member remains ("Stopping and withdrawing"): the
  leaver's queued prompts and untaken steers are withdrawn. A close answers
  them as cancelled, and an input end traces them. A close also answers the
  leaver's running prompt, and each steer its turn has taken, as cancelled. The turn that the leaver's prompt
  started goes on, and its permission requests go to the next main. The model
  keeps steers in the queue with prompts, so the queue stands
  for both.
- The last member's leave ("Leaving a session" and "Keeping turns after a
  disconnect"): it stops the running turn, whoever started it, saved as
  interrupted, on a close, and on an input end unless the leaver or the turn's
  sender kept (handleCloseSession and closeSession, and runServer's end loop
  with runningTurnKeeps and releaseMembershipAt, in src/acp/server.zig): a
  turn that goes on past the last leave, when its sender has no queued prompt
  that could start in that step, was kept, on an input end
  (LastLeaveStopsUnkeptTurn). The other half: an input end where the leaver or
  the turn's sender kept leaves a turn of that sender running
  (LastInputEndKeepsKeptTurn). The turn's sender is the client whose prompt or
  steer started it, also a queued prompt's client, and the turn keeps by that
  sender's keep, recorded as its input arrived (turnKeep). A close ends all
  work in the session: it also ends every queued prompt, the leaver's and those
  that an earlier last leave left to run, as closeSession drains the whole line
  (LastCloseEndsQueuedWork). After an input end, the queued prompts still run,
  and a kept turn finishes first.
- Left work: a leave that leaves a member behind never cancels or answers
  another client's turn or queued prompt (LeaveAffectsOnlyOwnInput). Left work
  is a turn or queued prompt that an earlier last leave left behind, or a
  running turn whose sender left while others remained.
- A queued prompt that a last leave left behind leaves the queue only by
  starting its turn, or by a last close.
- A join does not change the queue, so a join never removes left work.
- The session closes once no member remains and no left work runs or waits.
  No other step closes it: the last holder's leave closes it, or, when left
  work still runs or waits, the end of that work does, as the last holder
  waits for a kept turn and then closes the session (releaseMembershipAt in
  src/acp/server.zig). A leave that only lets go of a session with no member
  left would leave it open with nobody holding it, and the process would never
  exit (LastHolderCloses). A leave decides by the members at that moment, under
  the audience lock, not by the standing it read earlier (ReadStanding).
- After the main client leaves, the next client in join order takes the turn's
  permission requests. A request is denied only when no member remains.
- The successor takes the mode and the settings. Closing the session for every
  client is not part of its role.
- The process exits once stdin has ended, no session has a client, and no turn
  runs.
- Only the main client's mode change applies.

Not modelled: host tools and journals, byte limits, a full disk, a slow peer,
the accept limit, and the traces. Permission requests stay design text in the
"Permission requests" section until the next slice, so the model keeps one
answering client.

Abstractions, which change no membership or turn state:
- No bytes. MaxQueue stands for the 64-entry queue.
- One permission request at a time. Joins and prompts are bounded, so the state
  space is finite.
*)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS Design, Mutant, Class, MaxQueue

Owner == "O"
Clients == {"O", "J1", "J2"}

VARIABLE s

\* The members, in join order.
Mem(x) == {x.members[i] : i \in 1..Len(x.members)}

InQ(q, c) == \E i \in 1..Len(q) : q[i] = c

Queued(x, c) == InQ(x.queue, c)

\* The main client: the first member in B. In current and A it is the owner pointer.
Main(x) ==
  IF Design = "B"
  THEN IF x.members = <<>> THEN "none" ELSE x.members[1]
  ELSE x.owner

Without(q, c) == SelectSeq(q, LAMBDA x : x # c)

\* A's hand-off target: the oldest remaining member, or the newest under the mutant.
NewOwner(rest) ==
  IF Design = "A"
  THEN IF Mutant = "aNewest" THEN rest[Len(rest)] ELSE rest[1]
  ELSE s.owner

NewMain(rest) == IF Design = "A" THEN NewOwner(rest) ELSE rest[1]

\* The mutants aFree and bFree keep a turn running after its last member has gone.
FreeMutant == (Mutant = "aFree" /\ Design = "A") \/ (Mutant = "bFree" /\ Design = "B")

\* The clients of left work that are still queued after a change to the queue.
Pruned(left, q) == {d \in left : InQ(q, d)}

\* The last holder closes a session that has no member left and no left work that runs or
\* waits. Every step that can leave the session so calls it: a leave, and the end of a turn,
\* which is the end of kept work (a kept turn, or the queued prompts a last input end leaves,
\* which still run). A turn nobody kept was cancelled by the last leave (LeaveOwn). The queue
\* clause is implied (IdleQueueEmpty) and kept so the close reads as its rule.
\* The step only decides the close (closing; close_decided in src/acp/server.zig, set in the
\* hold of keepIfLastHolder's final look): CloseStarts closes the session in a later step, as
\* releaseMembershipAt calls closeSession after the decision.
CloseIfLast(x) ==
  IF x.members = <<>> /\ x.turn = "idle" /\ x.queue = <<>> THEN [x EXCEPT !.closing = TRUE] ELSE x

\* The two mutants of the last holder's close act on a standing their leaver read before the
\* leave (ReadStanding), as two clients that end at once can.
StaleMutant == Mutant \in {"holderKeepsOpen", "staleClose", "staleFollows"}

\* The keep that the next turn carries (turnKeep, ActivePrompt.keep_turn in src/acp/server.zig):
\* its own sender's, which the queued prompt recorded as it arrived. The mutants are fx before
\* startNextTurn set it: the record kept the keep of the turn before. keepCarriesKept carries a
\* kept turn's keep on to the next sender's turn, and keepCarriesUnkept carries an unkept one.
NextKeep(x) ==
  IF (Mutant = "keepCarriesKept" /\ x.turnKeep) \/ (Mutant = "keepCarriesUnkept" /\ ~x.turnKeep)
  THEN x.turnKeep
  ELSE x.keep[Head(x.queue)]

\* The next queued prompt starts a turn, or the turn goes idle.
StartNext(x) ==
  IF x.queue = <<>>
  THEN [x EXCEPT !.turn = "idle", !.turnSender = "none", !.turnKeep = FALSE, !.lastLeft = {}]
  ELSE [x EXCEPT !.turn = "running", !.turnSender = Head(x.queue), !.turnKeep = NextKeep(x),
                 !.queue = Tail(x.queue), !.lastLeft = Pruned(x.lastLeft, Tail(x.queue))]

\* lastLeft holds the queued prompts that a last leave left behind. A queued prompt of a
\* client that left while another member remained is withdrawn by its leave, so it is
\* never in the queue at all.
Init ==
  \E k \in [Clients -> BOOLEAN] :
    s = [members |-> <<Owner>>, sess |-> TRUE, owner |-> Owner,
         conn |-> [c \in Clients |-> TRUE], keep |-> k,
         turn |-> "idle", turnSender |-> "none", turnKeep |-> FALSE, queue |-> <<>>, lastLeft |-> {},
         askOpen |-> FALSE, askTo |-> "none", askEnd |-> "none",
         procAlive |-> TRUE, crashed |-> FALSE, modeSetBy |-> "none",
         joinsLeft |-> 2, promptsLeft |-> 3, asksLeft |-> 2,
         saw |-> [c \in Clients |-> "none"], pend |-> FALSE, held |-> {},
         closing |-> FALSE, joinedClosing |-> FALSE]

\* A client joins the open session. A join never changes the queue. The mutant
\* joinWithdraws empties the queue, and the left work in it, when a client joins a
\* session with no member. A join never finds a session whose close was decided
\* (joinSession reads close_decided in its audience hold and answers -32002); the mutant
\* joinWhileClosing is fx before that mark, where a client joined between the last
\* holder's decision and the close.
Join(c) ==
  /\ s.procAlive /\ s.sess /\ c \notin Mem(s) /\ c \notin s.held /\ s.conn[c] /\ s.joinsLeft > 0
  /\ (~s.closing \/ Mutant = "joinWhileClosing")
  /\ s' = [s EXCEPT !.members = Append(s.members, c),
                    !.joinedClosing = s.joinedClosing \/ s.closing,
                    !.owner = IF Design = "A" /\ s.members = <<>> THEN c ELSE s.owner,
                    !.queue = IF Mutant = "joinWithdraws" /\ s.members = <<>> THEN <<>> ELSE s.queue,
                    !.lastLeft = IF Mutant = "joinWithdraws" /\ s.members = <<>> THEN {} ELSE s.lastLeft,
                    !.joinsLeft = s.joinsLeft - 1]

\* current: the owner's leave closes the session for everyone (closeSession and
\* closeAllSessions in src/acp/server.zig). The followers stay listed until they leave.
CurrentOwnerLeave(c, kind) ==
  [s EXCEPT !.members = Without(s.members, c), !.sess = FALSE,
            !.turn = "idle", !.turnSender = "none", !.queue = <<>>, !.lastLeft = {},
            !.askOpen = FALSE, !.askTo = "none",
            !.askEnd = IF s.askOpen THEN "denied" ELSE s.askEnd,
            !.conn = IF kind = "input" THEN [s.conn EXCEPT ![c] = FALSE] ELSE s.conn]

\* A member leaves, by a close (kind "close") or an input end (kind "input").
\* While another member remains, the leaver's queued prompts are withdrawn, and no turn is
\* cancelled: the leaver's own running turn goes on. When the last member leaves, it cancels
\* the running turn, whoever started it, on a close, and on an input end unless the leaver or
\* the turn's sender kept. A last close also ends every queued prompt, the leaver's and those
\* that an earlier last leave left to run; after a last input end they stay as left work. The
\* mutant lastCloseKeepsLeftWork withdraws only the closer's own on a last close, so a left
\* prompt starts. The mutant leftTurnRuns is the model before the turn rule:
\* the last leave cancels only the leaver's own turn. A turn keeps by the keep its record
\* carries (turnKeep; runningTurnKeeps in src/acp/server.zig), which the rules state as its
\* sender's keep. The mutant closeCancelsOthers cancels a
\* running turn of another client on a close that leaves a member behind. The mutant
\* leaveKeepsQueue keeps a leaver's queue on an input end while another member remains. The
\* mutant lastStopsKept stops the running turn at the last input end even when it was kept.
\* The mutant stopKeptQueued stops it there only while the turn's sender has a prompt queued.
LeaveOwn(c, kind) ==
  LET rest == Without(s.members, c)
      \* The mutant staleFollows is fx before the last leave decided by the members at that
      \* moment: a leaver that read the session with another member leaves as a follower,
      \* withdrawing its queued prompts, and then, with nobody left, closes at once unless it or
      \* the turn's sender keeps (closeAllSessions, detachFollowerAt and releaseMembershipAt).
      staleOthers == Mutant = "staleFollows" /\ kind = "input" /\ s.saw[c] = "others"
      lastLeave == rest = <<>> /\ ~staleOthers
      cancelLast == lastLeave /\ s.turn = "running"
                    /\ (kind = "close" \/ Mutant = "lastStopsKept"
                        \/ (Mutant = "stopKeptQueued" /\ Queued(s, s.turnSender))
                        \/ (~(s.keep[c] \/ s.turnKeep) /\ Mutant # "lastNoCancel"))
                    /\ (Mutant # "leftTurnRuns" \/ s.turnSender = c)
      cancelOther == Mutant = "closeCancelsOthers" /\ kind = "close" /\ ~lastLeave
                     /\ s.turn = "running" /\ s.turnSender # c
      cancelRunning == cancelLast \/ cancelOther
      withdrawn == kind = "close" \/ (~lastLeave /\ Mutant # "leaveKeepsQueue")
      lastClose == lastLeave /\ kind = "close" /\ Mutant # "lastCloseKeepsLeftWork"
      q1 == IF lastClose THEN <<>> ELSE IF withdrawn THEN Without(s.queue, c) ELSE s.queue
      left1 == Pruned(s.lastLeft, q1)
               \cup (IF lastLeave /\ kind = "input" /\ InQ(q1, c) THEN {c} ELSE {})
      x1 == [s EXCEPT !.members = rest,
                      !.queue = q1,
                      !.lastLeft = left1,
                      !.owner = IF Design = "A" /\ Main(s) = c
                                THEN IF rest = <<>> THEN "none" ELSE NewOwner(rest)
                                ELSE s.owner,
                      !.conn = IF kind = "input" THEN [s.conn EXCEPT ![c] = FALSE] ELSE s.conn]
      x2 == IF cancelRunning
            THEN StartNext([x1 EXCEPT !.askOpen = FALSE, !.askTo = "none",
                                      !.askEnd = IF s.askOpen
                                                 THEN (IF rest = <<>> THEN "denied" ELSE "cancelled")
                                                 ELSE s.askEnd])
            ELSE IF s.askOpen /\ Main(s) = c
                 THEN IF rest = <<>>
                      THEN [x1 EXCEPT !.askOpen = FALSE, !.askTo = "none", !.askEnd = "denied"]
                      ELSE [x1 EXCEPT !.askTo = IF Mutant = "aCaptured" /\ Design = "A"
                                                THEN s.askTo ELSE NewMain(rest)]
                 ELSE x1
      x3 == [x2 EXCEPT !.sess = IF FreeMutant /\ rest = <<>> /\ x2.turn = "running" THEN FALSE ELSE x2.sess]
      \* The mutant holderKeepsOpen is fx before releaseMembershipAt: a leaver that read the
      \* session with another member only lets go of it, even when nobody is left. The mutant
      \* staleClose closes the session when its leaver read it with no other member, even when a
      \* client joined since.
      keepsAny == s.keep[c] \/ (s.turn = "running" /\ s.turnKeep)
      x4 == IF staleOthers /\ rest = <<>> /\ ~keepsAny
            THEN [x3 EXCEPT !.sess = FALSE, !.turn = "idle", !.turnSender = "none",
                            !.queue = <<>>, !.lastLeft = {}, !.askOpen = FALSE, !.askTo = "none",
                            !.askEnd = IF x3.askOpen THEN "denied" ELSE x3.askEnd]
            ELSE IF Mutant = "holderKeepsOpen" /\ s.saw[c] = "others" THEN x3
            ELSE IF Mutant = "staleClose" /\ s.saw[c] = "alone" THEN [x3 EXCEPT !.sess = FALSE]
            ELSE IF Mutant = "staleHolders" /\ rest = <<>> /\ s.held # {} THEN x3
            ELSE CloseIfLast(x3)
  \* The mutant waitNoRecheck is fx's last holder before it looked at the members again after
  \* its wait: it decides to close as it leaves, and closes once the kept work ends, even when a
  \* client joined during the wait (pend; releaseMembershipAt in src/acp/server.zig).
  \* The mutant staleHolders is fx before keepIfLastHolder: a leaver that leaves a member behind
  \* decides that it does not hold the session last, and lowers the holder count in a later step
  \* (held, LetGo). A last member that looks at the count before that sees a hold besides its
  \* own, so it only lets go too, and nobody closes the session.
  IN [x4 EXCEPT !.saw = [s.saw EXCEPT ![c] = "none"],
                !.pend = (Mutant = "waitNoRecheck" /\ x4.sess /\ rest = <<>>),
                !.held = IF Mutant = "staleHolders" /\ rest # <<>> THEN s.held \cup {c} ELSE s.held]

\* A member leaves, by session/close or by its input ending.
Leave(c, kind) ==
  /\ s.procAlive
  /\ c \in Mem(s)
  /\ s' = IF Design = "current" /\ c = s.owner THEN CurrentOwnerLeave(c, kind) ELSE LeaveOwn(c, kind)

\* A member reads its standing: whether another member has the session. Only the two mutants
\* of the last holder's close act on it, so the design configs leave the step out.
ReadStanding(c) ==
  /\ StaleMutant /\ s.procAlive /\ c \in Mem(s) /\ s.saw[c] = "none"
  /\ s' = [s EXCEPT !.saw = [s.saw EXCEPT ![c] = IF Len(s.members) > 1 THEN "others" ELSE "alone"]]

\* The mutant staleHolders: a leaver that decided it was not the last holder lowers the holder
\* count. It does not look again, so it never closes the session.
LetGo(c) ==
  /\ Mutant = "staleHolders" /\ s.procAlive /\ c \in s.held
  /\ s' = [s EXCEPT !.held = s.held \ {c}]

\* A client's input ends. A client that is not a member only loses its connection.
InputEnd(c) ==
  /\ Class = "all"
  /\ s.conn[c]
  /\ IF c \in Mem(s)
     THEN Leave(c, "input")
     ELSE s' = [s EXCEPT !.conn = [s.conn EXCEPT ![c] = FALSE]]

\* A member sends a prompt. It starts a turn, or it waits in the queue behind the running turn.
Prompt(c) ==
  /\ s.procAlive /\ s.sess /\ c \in Mem(s) /\ s.promptsLeft > 0 /\ ~Queued(s, c)
  /\ IF s.turn = "idle"
     THEN s' = [s EXCEPT !.turn = "running", !.turnSender = c, !.turnKeep = s.keep[c],
                         !.promptsLeft = s.promptsLeft - 1]
     ELSE /\ Len(s.queue) < MaxQueue
          /\ s' = [s EXCEPT !.queue = Append(s.queue, c), !.promptsLeft = s.promptsLeft - 1]

\* The running turn asks for permission from the current main (PermissionToMain).
AskPerm ==
  /\ s.procAlive /\ s.sess /\ s.turn = "running" /\ ~s.askOpen
  /\ s.members # <<>> /\ s.asksLeft > 0
  /\ s' = [s EXCEPT !.askOpen = TRUE, !.askTo = Main(s), !.askEnd = "none",
                    !.asksLeft = s.asksLeft - 1]

\* The addressed client answers the open request.
Answer(c) ==
  /\ s.procAlive /\ s.askOpen /\ s.askTo = c /\ s.conn[c] /\ c \in Mem(s)
  /\ s' = [s EXCEPT !.askOpen = FALSE, !.askTo = "none", !.askEnd = "answered"]

\* The running turn ends once no question is open. With no member left, the last holder,
\* which waited for this kept work, closes the session once no left work remains
\* (releaseMembershipAt in src/acp/server.zig).
TurnFinish ==
  /\ s.procAlive /\ s.turn = "running" /\ ~s.askOpen
  /\ s' = IF s.pend /\ StartNext(s).turn = "idle"
          THEN [StartNext(s) EXCEPT !.sess = FALSE, !.pend = FALSE]
          ELSE CloseIfLast(StartNext(s))

\* A member sends session/cancel. The open question is cancelled, and the turn ends.
CancelTurn(c) ==
  /\ s.procAlive /\ s.sess /\ s.turn = "running" /\ c \in Mem(s)
  /\ s' = StartNext([s EXCEPT !.askOpen = FALSE, !.askTo = "none",
                              !.askEnd = IF s.askOpen THEN "cancelled" ELSE s.askEnd])

\* A member sets the mode. Only the main's change applies (MainChangesModeOnly).
SetMode(c) ==
  /\ s.procAlive /\ s.sess /\ c \in Mem(s)
  /\ (c = Main(s) \/ Mutant = "modeAny")
  /\ s' = [s EXCEPT !.modeSetBy = c]

\* The close that the last holder decided (closeSession in src/acp/server.zig): the session
\* closes, every member it has is dropped (closeMembers), and its turn, its queued prompts
\* and its open question end. Without the join that the mark refuses, it has no member, turn
\* or queue here.
CloseStarts ==
  /\ s.procAlive /\ s.closing
  /\ s' = [s EXCEPT !.closing = FALSE, !.sess = FALSE, !.members = <<>>,
                    !.owner = IF Design = "A" THEN "none" ELSE s.owner,
                    !.turn = "idle", !.turnSender = "none", !.turnKeep = FALSE,
                    !.queue = <<>>, !.lastLeft = {}, !.askOpen = FALSE, !.askTo = "none",
                    !.askEnd = IF s.askOpen THEN "denied" ELSE s.askEnd]

\* The process crashes. Its memory and its connections are gone (Class all only).
Crash ==
  /\ Class = "all" /\ s.procAlive /\ ~s.crashed
  /\ s' = [s EXCEPT !.procAlive = FALSE, !.crashed = TRUE, !.members = <<>>,
                    !.sess = FALSE, !.owner = "none", !.conn = [c \in Clients |-> FALSE],
                    !.turn = "idle", !.turnSender = "none", !.queue = <<>>, !.lastLeft = {},
                    !.askOpen = FALSE, !.askTo = "none", !.held = {}, !.closing = FALSE]

\* Stdin has ended, no member, no turn, no session: the process exits.
ProcExit ==
  /\ s.procAlive /\ ~s.conn[Owner] /\ s.members = <<>> /\ s.turn = "idle" /\ ~s.sess
  /\ s' = [s EXCEPT !.procAlive = FALSE]

\* The mutant exits while a member is still served.
ExitEarly ==
  /\ Mutant = "exitEarly" /\ s.procAlive /\ ~s.conn[Owner] /\ s.members # <<>>
  /\ s' = [s EXCEPT !.procAlive = FALSE]

Next ==
  \/ \E c \in Clients : Join(c)
  \/ \E c \in Clients : Leave(c, "close")
  \/ \E c \in Clients : InputEnd(c)
  \/ \E c \in Clients : Prompt(c)
  \/ AskPerm
  \/ \E c \in Clients : Answer(c)
  \/ TurnFinish
  \/ CloseStarts
  \/ \E c \in Clients : CancelTurn(c)
  \/ \E c \in Clients : ReadStanding(c)
  \/ \E c \in Clients : LetGo(c)
  \/ \E c \in Clients : SetMode(c)
  \/ Crash
  \/ ProcExit
  \/ ExitEarly

Fairness == WF_s(TurnFinish) /\ WF_s(CloseStarts) /\ WF_s(ProcExit) /\ WF_s(\E c \in Clients : Answer(c))

Spec == Init /\ [][Next]_s /\ Fairness

\* While any member has the session, it is open ("Following a session").
StaysOpenWhileMember == s.members # <<>> => s.sess

\* The session is freed only when no member remains and no left work runs or waits.
SessionFreedWhenIdle == (~s.sess) => (s.members = <<>> /\ s.turn = "idle" /\ s.queue = <<>>)

\* The last holder of a shared session closes it: an open session always has a member, or
\* left work that runs or waits. Its turn has ended when it closes (NoDanglingClient). Its
\* other half, that a session with a member left stays open, is StaysOpenWhileMember.
\* A session whose close was decided is closing (CloseStarts closes it).
LastHolderCloses == (s.sess /\ ~s.closing /\ s.members = <<>>) => (s.turn = "running" \/ s.queue # <<>>)

\* No client joins a session whose close was decided: a join comes before the decision, and the
\* closer sees the member, or after it, and is refused (close_decided and joinSession in
\* src/acp/server.zig and src/acp/sessions.zig). The mutant joinWhileClosing breaks it, and also
\* LastKeepQueueRuns: a client that joined in the window and left its queued prompts as kept work
\* loses them to the close the last holder decided.
NoJoinWhileClosing == ~s.joinedClosing

\* A queued prompt waits only behind a running turn: a turn's end starts the next one.
IdleQueueEmpty == s.turn = "idle" => s.queue = <<>>

\* With members, exactly one main, the oldest in join order ("Following a session").
OneMainInJoinOrder == s.members # <<>> => Main(s) = s.members[1]

\* An open question goes to the current main, and only while a member remains ("Permission requests").
PermissionToMain == s.askOpen => (s.members # <<>> /\ s.askTo = Main(s))

\* The session, its turn and its open question never name a client that has left. A running
\* turn may outlive its sender while members remain (see Left work in the header). A close
\* answers the sender's own running prompt and its taken steers at once. A later answer for the
\* prompt is dropped with a trace, as answerTurnPrompt does with answered_at_close in
\* src/acp/server.zig; a taken steer is no longer in the turn's list, so no later answer comes for it.
NoDanglingClient ==
  /\ (s.askOpen => (s.askTo \in Mem(s)))
  /\ (Design = "A" => IF s.members = <<>> THEN s.owner = "none" ELSE s.owner \in Mem(s))
  /\ (s.turn = "running" => s.sess)

\* The process is gone only when no member and no turn remain.
NoExitWhileServing == ~s.procAlive => (s.members = <<>> /\ s.turn = "idle" /\ ~s.sess)

\* Only the main's mode change applies.
MainChangesModeOnly ==
  [][ (s'.modeSetBy # s.modeSetBy /\ s'.modeSetBy # "none") => (s'.modeSetBy = Main(s)) ]_s

\* A question is denied only by the step that removes the last member.
DeniedOnlyWhenNoMember ==
  [][ (s'.askEnd = "denied" /\ s.askEnd # "denied") => (s'.members = <<>>) ]_s

\* Once stdin has ended and the last member has left and the turn has ended, the process
\* exits, unless a client joins first and the session is no longer idle. A join after idle
\* is not a failure, so the property is "idle leads to exit or to a change out of idle".
Idle == ~s.conn[Owner] /\ s.members = <<>> /\ s.turn = "idle"
ExitsWhenIdle == Idle ~> (~s.procAlive \/ ~Idle)

\* Leaving while another member remains: a prompt that its sender left behind never starts a
\* turn. Such a prompt is withdrawn by its leave, so no step may start a queued prompt whose
\* sender is not a member, unless a last leave left it behind (lastLeft).
LeftInputNeverRuns ==
  [][ ~ (\E d \in Clients :
           /\ Queued(s, d) /\ d \notin Mem(s) /\ d \notin s.lastLeft
           /\ s'.turn = "running" /\ s'.turnSender = d /\ s'.procAlive) ]_s

\* The last member's leave: a queued prompt that it left behind leaves the queue only by
\* starting its turn, or by a later last close, which ends all work (LastCloseEndsQueuedWork).
\* A join, or a leave or a close that leaves a member behind, does not remove it. The name is
\* kept from the keep case that started the rule.
LastCloseStep == \E c \in Clients : s.members = <<c>> /\ s'.members = <<>> /\ s.conn[c] /\ s'.conn[c]

LastKeepQueueRuns ==
  [][ LastCloseStep \/
      \A d \in Clients :
        (d \in s.lastLeft /\ Queued(s, d) /\ ~Queued(s', d) /\ s'.procAlive)
          => s'.turnSender = d ]_s

\* Left work: a close or a leave by one client that leaves a member behind never cancels a
\* running turn of another client, and never removes another client's queued prompt except by
\* starting it. The queue clause also covers the members' own queued prompts, which a leave of
\* another member must not touch. The last leave is LastLeaveStopsUnkeptTurn's.
LeaveAffectsOnlyOwnInput ==
  [][ \A c \in Clients :
        (c \in Mem(s) /\ c \notin Mem(s') /\ s'.members # <<>> /\ s'.procAlive) =>
          ( ((s.turn = "running" /\ s.turnSender # c) => (s'.turn = "running" /\ s'.turnSender = s.turnSender))
            /\ (\A d \in Clients : (d # c /\ Queued(s, d) /\ ~Queued(s', d)) => s'.turnSender = d) ) ]_s

\* The last member's leave stops the running turn, whoever started it, on a close, and on an
\* input end unless the leaver or the turn's sender kept ("Leaving a session" and "Keeping turns
\* after a disconnect" in src/protocol/spec/sh-fx.md; handleCloseSession and closeSession, and
\* runServer's end loop with runningTurnKeeps and releaseMembershipAt, in src/acp/server.zig).
\* A close keeps the leaver's connection and an input end drops it. The same turn goes on only
\* when its sender has no queued prompt that could start in the step. Its other half is
\* LastInputEndKeepsKeptTurn.
LastLeaveStopsUnkeptTurn ==
  [][ \A c \in Clients :
        (s.members = <<c>> /\ s'.members = <<>> /\ s'.procAlive
         /\ s.turn = "running" /\ ~Queued(s, s.turnSender)
         /\ s'.turn = "running" /\ s'.turnSender = s.turnSender)
          => (s.conn[c] /\ ~s'.conn[c] /\ (s.keep[c] \/ s.keep[s.turnSender])) ]_s

\* The last member's input end keeps its queued prompts: they stay as left work and run, or one
\* of them starts in the step ("Keeping turns after a disconnect" in src/protocol/spec/sh-fx.md:
\* with keep and without it, "the prompts it queued still run"). The last member is the one that
\* leaves no member behind at that moment, whatever standing it read before.
LastInputEndKeepsQueue ==
  [][ \A c \in Clients :
        (s.members = <<c>> /\ s'.members = <<>> /\ s.conn[c] /\ ~s'.conn[c] /\ s'.procAlive /\ Queued(s, c))
          => (Queued(s', c) \/ s'.turnSender = c) ]_s

\* The last member's close ends every queued prompt in the session: its own, and those that an
\* earlier last leave left to run. None is left, and none starts in the step ("Leaving a
\* session" in src/protocol/spec/sh-fx.md; closeSession and cancelAndReapPrompt in
\* src/acp/server.zig, which drain the whole line). A close keeps the leaver's connection. The
\* running turn's stop is LastLeaveStopsUnkeptTurn's.
LastCloseEndsQueuedWork ==
  [][ \A c \in Clients :
        (s.members = <<c>> /\ s'.members = <<>> /\ s.conn[c] /\ s'.conn[c] /\ s'.procAlive)
          => (s'.queue = <<>> /\ (s'.turn = "running" => s'.turnSender = s.turnSender)) ]_s

\* The last member's input end, when the leaver or the turn's sender kept the running turn,
\* leaves that same turn running ("Keeping turns after a disconnect"; runServer's end loop with
\* runningTurnKeeps and releaseMembershipAt in src/acp/server.zig). An input end drops the
\* leaver's connection, and a close keeps it. The model has no turn id, so a turn of the same
\* sender after the step stands for the kept turn; a stop that the sender's own next queued prompt
\* follows in the same step is not told apart. This is the other half of LastLeaveStopsUnkeptTurn.
\* The mutant lastStopsKept breaks it, and so does stopKeptQueued, which stops the kept turn only
\* while its sender has a prompt queued.
LastInputEndKeepsKeptTurn ==
  [][ \A c \in Clients :
        (s.members = <<c>> /\ s'.members = <<>> /\ s'.procAlive /\ s.conn[c] /\ ~s'.conn[c]
         /\ s.turn = "running"
         /\ (s.keep[c] \/ s.keep[s.turnSender]))
          => (s'.turn = "running" /\ s'.turnSender = s.turnSender) ]_s

\* The last member's leave: its own running turn stays running after its input ends only when
\* the member kept it ("Keeping turns after a disconnect"). The queue must not move in that
\* step, so a queued prompt that starts in the step is not counted. The rule is an action
\* because the keep flag and the leave are both part of the step. Its converse is part of
\* LastInputEndKeepsKeptTurn.
LastLeaverRule ==
  [][ \A c \in Clients :
        (s.members = <<c>> /\ s'.members = <<>> /\ s.turn = "running" /\ s.turnSender = c
         /\ s'.turn = "running" /\ s'.turnSender = c /\ s'.queue = s.queue)
          => (s.keep[c] /\ s.conn[c] /\ ~s'.conn[c]) ]_s

====
