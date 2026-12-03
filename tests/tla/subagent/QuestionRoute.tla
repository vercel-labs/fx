---------------------------- MODULE QuestionRoute ----------------------------
(***************************************************************************)
(* Where a subagent's question goes (`ask_user_question` in                *)
(* src/tools/agent/ask_user_question.zig, posted as the child's own        *)
(* message through `messageParent` in src/host/subagent/tool_host.zig).    *)
(*                                                                         *)
(* main has two children, c and d, and c has a child of its own, g. A      *)
(* child never opens a question box: its question goes to its parent as    *)
(* its own message, and the child goes on or ends its turn. The parent     *)
(* reads it when its turn can take mail, then answers with a message back, *)
(* relays it to its own parent as a question of its own, or, when it is    *)
(* main, asks the user in main's own box and answers with what the user    *)
(* said. A parent can be busy in a long tool call, the user can press Esc  *)
(* on main's box or stop any turn, and a parent can close a child, which   *)
(* closes the child's own children too. Each mailbox holds at most Cap     *)
(* messages; a question fx cannot post is answered at once with why.       *)
(*                                                                         *)
(* A question is a pair <<asker, about>>: `about` is the child it is for,  *)
(* the asker itself or a child whose question the asker relays.            *)
(*                                                                         *)
(* Today = TRUE is fx before this change: a child's question opens a box   *)
(* on the user's screen, named for the child, and its parent never hears   *)
(* of it. Mutant names one planted defect, or "none".                      *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Cap, Today, Mutant

Main == "main"
Children == {"c", "d", "g"}
Agents == {Main} \cup Children
Parent == [c |-> Main, d |-> Main, g |-> "c"]
None == "none"

\* The children a close of `a` closes: `a` and every child below it.
Below(a) == IF a = "c" THEN {"c", "g"} ELSE {a}

Msg == [kind : {"question", "answer"}, from : Agents, about : Children]

VARIABLES
    turn,     \* each agent's turn: idle, running, in a long tool, or held by its box
    open,     \* whether each child is still open
    asked,    \* the questions asked, as <<asker, about>>
    told,     \* the questions fx could not post, which their asker read at once
    mail,     \* each agent's mailbox, oldest first
    known,    \* the questions an agent read from its children and has not answered
    holds,    \* the children whose answer an agent holds, from its parent or the user
    got,      \* the children that read the answer to their own question
    boxOwner, \* the agent whose question box is on the user's screen, or None
    boxAbout  \* the child that box asks about, or None

box == <<boxOwner, boxAbout>>
vars == <<turn, open, asked, told, mail, known, holds, got, boxOwner, boxAbout>>

TypeOK ==
    /\ turn \in [Agents -> {"idle", "running", "tool", "boxed"}]
    /\ open \in [Children -> BOOLEAN]
    /\ asked \subseteq (Children \X Children)
    /\ told \subseteq asked
    /\ mail \in [Agents -> Seq(Msg)]
    /\ known \in [Agents -> SUBSET (Children \X Children)]
    /\ holds \in [Agents -> SUBSET Children]
    /\ got \subseteq Children
    /\ boxOwner \in Agents \cup {None}
    /\ boxAbout \in Children \cup {None}
    /\ (boxOwner = None) = (boxAbout = None)

Init ==
    /\ turn = [a \in Agents |-> "idle"]
    /\ open = [c \in Children |-> TRUE]
    /\ asked = {}
    /\ told = {}
    /\ mail = [a \in Agents |-> <<>>]
    /\ known = [a \in Agents |-> {}]
    /\ holds = [a \in Agents |-> {}]
    /\ got = {}
    /\ boxOwner = None
    /\ boxAbout = None

Live(a) == IF a = Main THEN TRUE ELSE open[a]

\* A turn starts and ends by itself, and can run a long tool call.
Start(a) ==
    /\ Live(a) /\ turn[a] = "idle"
    /\ turn' = [turn EXCEPT ![a] = "running"]
    /\ UNCHANGED <<open, asked, told, mail, known, holds, got, box>>

Finish(a) ==
    /\ turn[a] = "running"
    /\ turn' = [turn EXCEPT ![a] = "idle"]
    /\ UNCHANGED <<open, asked, told, mail, known, holds, got, box>>

\* A running turn takes its waiting mail at the step boundary before its
\* next model request, so a new tool call, main's box included, starts only
\* with no mail waiting (`takeSteeringBoundaryIntoInner` in
\* src/libfx/agent/worker_runtime.zig).
BeginTool(a) ==
    /\ turn[a] = "running"
    /\ mail[a] = <<>>
    /\ turn' = [turn EXCEPT ![a] = "tool"]
    /\ UNCHANGED <<open, asked, told, mail, known, holds, got, box>>

EndTool(a) ==
    /\ turn[a] = "tool"
    /\ turn' = [turn EXCEPT ![a] = "running"]
    /\ UNCHANGED <<open, asked, told, mail, known, holds, got, box>>

\* Where fx posts a child's question: its parent, or main for the
\* route_to_main defect.
Target(a) == IF Mutant = "route_to_main" THEN Main ELSE Parent[a]

CanPost(to) == Live(to) /\ (Mutant = "no_cap" \/ Len(mail[to]) < Cap)

\* Child a asks about s: its own question, or one it read from its child.
Ask(a, s) ==
    /\ open[a] /\ turn[a] = "running"
    /\ <<a, s>> \notin asked
    /\ s = a \/ \E k \in Children : <<k, s>> \in known[a]
    /\ asked' = asked \cup {<<a, s>>}
    /\ IF Today
         THEN /\ boxOwner = None
              /\ boxOwner' = a /\ boxAbout' = s
              /\ turn' = [turn EXCEPT ![a] = "boxed"]
              /\ UNCHANGED <<mail, told>>
         ELSE /\ IF CanPost(Target(a))
                   THEN /\ mail' = [mail EXCEPT ![Target(a)] = Append(@, [kind |-> "question", from |-> a, about |-> s])]
                        /\ UNCHANGED told
                   ELSE /\ told' = IF Mutant = "silent_drop" THEN told ELSE told \cup {<<a, s>>}
                        /\ UNCHANGED mail
              /\ UNCHANGED <<box, turn>>
    /\ UNCHANGED <<open, known, holds, got>>

\* fx hands an agent's oldest message to its turn: at a step boundary of a
\* running turn, or as the start of its next one. A turn inside a long tool
\* call, or held by its own box, takes nothing until it is back. The
\* idle_only defect hands mail only to an idle agent, so a parent whose turn
\* keeps running never reads its child's question.
Take(a) ==
    /\ Live(a)
    /\ turn[a] \in (IF Mutant = "idle_only" THEN {"idle"} ELSE {"idle", "running"})
    /\ mail[a] /= <<>>
    /\ LET m == Head(mail[a]) IN
         /\ mail' = [mail EXCEPT ![a] = Tail(@)]
         /\ turn' = [turn EXCEPT ![a] = IF @ = "idle" THEN "running" ELSE @]
         /\ IF m.kind = "question"
              THEN /\ known' = [known EXCEPT ![a] = @ \cup {<<m.from, m.about>>}]
                   /\ UNCHANGED <<holds, got>>
              ELSE /\ IF m.about = a
                        THEN /\ got' = got \cup {a}
                             /\ UNCHANGED holds
                        ELSE /\ holds' = [holds EXCEPT ![a] = @ \cup {m.about}]
                             /\ UNCHANGED got
                   /\ UNCHANGED known
    /\ UNCHANGED <<open, asked, told, box>>

\* main asks the user in its own box about a question it read.
AskUser(s) ==
    /\ turn[Main] = "running" /\ boxOwner = None /\ mail[Main] = <<>>
    /\ \E k \in Children : <<k, s>> \in known[Main]
    /\ boxOwner' = Main /\ boxAbout' = s
    /\ turn' = [turn EXCEPT ![Main] = "boxed"]
    /\ UNCHANGED <<open, asked, told, mail, known, holds, got>>

\* The user answers the box: main holds the answer. A box a child opened
\* (Today) answers that child.
UserAnswers ==
    /\ boxOwner /= None
    /\ boxOwner' = None /\ boxAbout' = None
    /\ turn' = [turn EXCEPT ![boxOwner] = "running"]
    /\ IF boxOwner = Main \/ boxAbout /= boxOwner
         THEN /\ holds' = [holds EXCEPT ![boxOwner] = @ \cup {boxAbout}]
              /\ UNCHANGED got
         ELSE /\ got' = got \cup {boxOwner}
              /\ UNCHANGED holds
    /\ UNCHANGED <<open, asked, told, mail, known>>

\* Esc on the box: its owner reads that the user cancelled it and goes on.
UserCancels ==
    /\ boxOwner /= None
    /\ boxOwner' = None /\ boxAbout' = None
    /\ turn' = [turn EXCEPT ![boxOwner] = "running"]
    /\ UNCHANGED <<open, asked, told, mail, known, holds, got>>

\* The user stops a turn. Its box goes with it; what it read stays.
UserStops(a) ==
    /\ turn[a] \in {"running", "tool", "boxed"}
    /\ turn' = [turn EXCEPT ![a] = "idle"]
    /\ IF boxOwner = a THEN boxOwner' = None /\ boxAbout' = None ELSE UNCHANGED box
    /\ UNCHANGED <<open, asked, told, mail, known, holds, got>>

\* Where an answer to child k goes: k, or d for the wrong_child defect.
AnswerTarget(k) == IF Mutant = "wrong_child" /\ k = "c" THEN "d" ELSE k

\* Parent p answers child k's question about s with a message, its own
\* decision or one it holds. A message to a closed child starts a new
\* subagent of that name, never the one that asked, so the answer reaches no
\* asker. A full mailbox refuses it, and p still knows the question.
Answer(p, k, s) ==
    /\ turn[p] = "running"
    /\ <<k, s>> \in known[p]
    /\ LET to == AnswerTarget(k) IN
         IF open[to] /\ Len(mail[to]) < Cap
           THEN /\ mail' = [mail EXCEPT ![to] = Append(@, [kind |-> "answer", from |-> p, about |-> s])]
                /\ known' = [known EXCEPT ![p] = @ \ {<<k, s>>}]
           ELSE IF ~open[to]
             THEN /\ known' = [known EXCEPT ![p] = @ \ {<<k, s>>}]
                  /\ UNCHANGED mail
             ELSE UNCHANGED <<mail, known>>
    /\ UNCHANGED <<turn, open, asked, told, holds, got, box>>

\* A parent closes a child and every child below it. Their turns, mail and
\* boxes go with them.
Close(k) ==
    /\ open[k] /\ Live(Parent[k])
    /\ LET gone == Below(k) IN
         /\ open' = [c \in Children |-> IF c \in gone THEN FALSE ELSE open[c]]
         /\ turn' = [a \in Agents |-> IF a \in gone THEN "idle" ELSE turn[a]]
         /\ mail' = [a \in Agents |-> IF a \in gone /\ Mutant /= "mail_after_close" THEN <<>> ELSE mail[a]]
         /\ IF boxOwner \in gone THEN boxOwner' = None /\ boxAbout' = None ELSE UNCHANGED box
    /\ UNCHANGED <<asked, told, known, holds, got>>

Next ==
    \/ \E a \in Agents : Start(a) \/ Finish(a) \/ BeginTool(a) \/ EndTool(a) \/ Take(a) \/ UserStops(a)
    \/ \E a \in Children, s \in Children : Ask(a, s)
    \/ \E s \in Children : AskUser(s)
    \/ UserAnswers \/ UserCancels
    \/ \E p \in Agents, k \in Children, s \in Children : Answer(p, k, s)
    \/ \E k \in Children : Close(k)

\* fx's own steps are fair: mail reaches a turn that can take it, a tool
\* call ends, and the user answers or cancels an open box.
Fairness ==
    /\ \A a \in Agents : WF_vars(Take(a)) /\ WF_vars(EndTool(a))
    /\ WF_vars(UserAnswers \/ UserCancels)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Rules.                                                                  *)

\* Only main asks the user.
NoChildAsksUser == boxOwner \in {None, Main}

\* A question waits only in its asker's parent's mailbox.
QuestionsGoUp ==
    \A a \in Agents : \A i \in 1..Len(mail[a]) :
        mail[a][i].kind = "question" => Parent[mail[a][i].from] = a

\* An answer waits only in the mailbox of the child that asked it, from that
\* child's parent.
AnswersReachAsker ==
    \A a \in Children : \A i \in 1..Len(mail[a]) :
        mail[a][i].kind = "answer" =>
            /\ mail[a][i].from = Parent[a]
            /\ <<a, mail[a][i].about>> \in asked

\* main's box asks only about a question main read, so it can say who asks.
BoxAboutKnownQuestion ==
    boxOwner = Main => \E k \in Children : <<k, boxAbout>> \in known[Main]

InMail(a, s) == \E i \in 1..Len(mail[Parent[a]]) :
    mail[Parent[a]][i] = [kind |-> "question", from |-> a, about |-> s]
AnswerWaits(a, s) == \E i \in 1..Len(mail[a]) :
    mail[a][i] = [kind |-> "answer", from |-> Parent[a], about |-> s]
Settled(a, s) == IF s = a THEN a \in got ELSE s \in holds[a]

\* Every question an open child asked is somewhere: read back to it as not
\* posted, waiting for its parent, read by its parent, waiting as an answer,
\* answered, or in the user's box (Today).
NoSilentLoss ==
    \A q \in asked :
        LET a == q[1]
            s == q[2]
        IN \/ ~open[a]
           \/ q \in told
           \/ InMail(a, s)
           \/ q \in known[Parent[a]]
           \/ AnswerWaits(a, s)
           \/ Settled(a, s)
           \/ (boxOwner = a /\ boxAbout = s)

MailboxBounded == \A a \in Agents : Len(mail[a]) <= Cap

\* A closed child holds no mail.
ClosedHoldsNothing == \A k \in Children : ~open[k] => mail[k] = <<>>

\* A question that waits for its parent is read once the parent can take it.
QuestionRead == \A a \in Children, s \in Children : InMail(a, s) ~> ~InMail(a, s)
=============================================================================
