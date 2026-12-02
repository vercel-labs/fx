--------------------------- MODULE TrustedContext ---------------------------
(***************************************************************************)
(* Which words auto mode's review trusts as the user's intent for a root   *)
(* agent's turn: the trusted root context (src/core/permissions/           *)
(* auto_classifier_context.zig) that each turn hands its reviews.          *)
(*                                                                         *)
(* Design "b" is fx: `auto_classifier_context.forTurn`, called once when   *)
(* a turn starts (`turnRootUserContext` in src/core/agent/runtime/         *)
(* orchestrator.zig). "today" and "today-3382" model fx before it, and "a" *)
(* is the design not taken.                                                *)
(*                                                                         *)
(* A message opens a turn. Its author is the user (typed in the terminal,  *)
(* sent by an ACP client, or given to fx ask) or an agent (a subagent's    *)
(* report or message, or a parent's message). The rule: the trusted        *)
(* context holds the user's own requests from the history and, only when   *)
(* the user wrote it, the message that opens the turn.                     *)
(*                                                                         *)
(* Paths that open a turn: a typed message, a posted agent message, a      *)
(* message queued behind a running turn, and the continuation of a turn a  *)
(* crash stopped, in the terminal or over ACP. A finished turn adds its    *)
(* opener to the history.                                                  *)
(*                                                                         *)
(* Design selects who builds the context:                                  *)
(*   "today"         each host builds it when it queues the message: the   *)
(*                   TUI puts back an agent message's context and keeps a  *)
(*                   continuation's author (#3357), the ACP continuation   *)
(*                   and the queue refresh after each finished turn take   *)
(*                   the opener's text as the user's                       *)
(*   "today-3382"    "today", and the ACP continuation keeps the author    *)
(*   "a"             every builder, the queue refresh too, applies the     *)
(*                   rule to the opener's author                           *)
(*   "b"             nothing is built when a message is queued; the turn   *)
(*                   builds its context once, when it starts, from its     *)
(*                   opener's author and the history at that time          *)
(* and planted mutations:                                                  *)
(*   "a-refresh-blind"    "a" with the refresh skipping the rule           *)
(*   "b-skip-rule"        "b" with the start skipping the rule             *)
(*   "b-queued-report"    "b" with a queued message losing its author      *)
(*   "b-continued-report" "b" with a continuation losing its author        *)
(*   "b-trust-none"       "b" trusting no opener                           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxMsgs,    \* messages that can be written
    MaxQueue,   \* turns queued at one time
    Design

Agents == {"child", "parent"}
Authors == {"user"} \cup Agents
None == 0

VARIABLES
    written,   \* the author of each message written so far
    hist,      \* the openers of finished turns, oldest first
    queue,     \* queued turns: [opener, who, ctx]
    run,       \* the running turn: [opener, who, ctx], or opener = None
    stopped    \* the turn a crash stopped: [opener, who], or opener = None

vars == <<written, hist, queue, run, stopped>>

Author(m) == written[m]
NoRun == [opener |-> None, who |-> "user", ctx |-> {}]
NoStop == [opener |-> None, who |-> "user"]

UserRequests(h) == {h[i] : i \in {j \in DOMAIN h : Author(h[j]) = "user"}}

(* The one rule.                                                           *)
Rule(who, opener, h) ==
    CASE Design = "b-trust-none" -> UserRequests(h)
      [] Design = "b-skip-rule" -> UserRequests(h) \cup {opener}
      [] OTHER -> UserRequests(h) \cup (IF who = "user" THEN {opener} ELSE {})

(* A context built from the opener's text with no look at its author.      *)
Blind(opener, h) == UserRequests(h) \cup {opener}

IsToday == Design \in {"today", "today-3382"}
BuildsAtQueue == Design \in {"today", "today-3382", "a", "a-refresh-blind"}

(* The author a queued or continued turn carries to its start.             *)
QueuedWho(a) == IF Design = "b-queued-report" THEN "user" ELSE a
ContinuedWho(w) == IF Design = "b-continued-report" THEN "user" ELSE w

(* The context a host builds when it queues a turn, by path.               *)
HostCtx(path, who, opener) ==
    IF ~BuildsAtQueue THEN {}
    ELSE IF IsToday THEN
        CASE path = "typed" -> Blind(opener, hist)
          [] path = "posted" -> Rule(who, opener, hist)
          [] path = "tui_continue" -> Rule(who, opener, hist)
          [] path = "acp_continue" ->
                IF Design = "today-3382" THEN Rule(who, opener, hist) ELSE Blind(opener, hist)
    ELSE Rule(who, opener, hist)

Init ==
    /\ written = <<>>
    /\ hist = <<>>
    /\ queue = <<>>
    /\ run = NoRun
    /\ stopped = NoStop

Write(author, path) ==
    /\ Len(written) < MaxMsgs
    /\ Len(queue) < MaxQueue
    /\ written' = Append(written, author)
    /\ LET m == Len(written) + 1
           who == IF author = "user" THEN "user" ELSE QueuedWho(author)
       IN queue' = Append(queue, [opener |-> m, who |-> who, ctx |-> HostCtx(path, who, m)])
    /\ UNCHANGED <<hist, run, stopped>>

UserTypes == Write("user", "typed")
AgentPosts(a) == Write(a, "posted")

Start ==
    /\ run.opener = None
    /\ stopped.opener = None
    /\ Len(queue) > 0
    /\ LET q == Head(queue) IN
       run' = [opener |-> q.opener, who |-> q.who,
               ctx |-> IF BuildsAtQueue /\ q.ctx # {} THEN q.ctx ELSE Rule(q.who, q.opener, hist)]
    /\ queue' = Tail(queue)
    /\ UNCHANGED <<written, hist, stopped>>

(* After a finished turn, each queued turn's built context takes the new   *)
(* history (refreshQueuedRootUserContext). "b" has none to refresh.        *)
Refreshed(q, h) ==
    CASE ~BuildsAtQueue -> q
      [] Design \in {"today", "today-3382", "a-refresh-blind"} -> [q EXCEPT !.ctx = Blind(q.opener, h)]
      [] OTHER -> [q EXCEPT !.ctx = Rule(q.who, q.opener, h)]

Finish ==
    /\ run.opener # None
    /\ LET h == Append(hist, run.opener) IN
       /\ hist' = h
       /\ queue' = [i \in DOMAIN queue |-> Refreshed(queue[i], h)]
    /\ run' = NoRun
    /\ UNCHANGED <<written, stopped>>

Crash ==
    /\ run.opener # None
    /\ stopped' = [opener |-> run.opener, who |-> run.who]
    /\ run' = NoRun
    /\ UNCHANGED <<written, hist, queue>>

Continue(path) ==
    /\ stopped.opener # None
    /\ Len(queue) < MaxQueue
    /\ LET who == ContinuedWho(stopped.who) IN
       queue' = <<[opener |-> stopped.opener, who |-> who, ctx |-> HostCtx(path, who, stopped.opener)]>> \o queue
    /\ stopped' = NoStop
    /\ UNCHANGED <<written, hist, run>>

Next ==
    \/ UserTypes
    \/ \E a \in Agents : AgentPosts(a)
    \/ Start
    \/ Finish
    \/ Crash
    \/ Continue("tui_continue")
    \/ Continue("acp_continue")

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ written \in Seq(Authors)
    /\ run.who \in Authors
    /\ stopped.who \in Authors

(* Only words the user wrote are trusted as the user's intent.             *)
TrustOnlyUser == \A m \in run.ctx : Author(m) = "user"

(* The user's own message is trusted for the turn it opens.                *)
OwnRequestTrusted == run.opener # None /\ Author(run.opener) = "user" => run.opener \in run.ctx

(* A turn an agent opened still trusts the user's earlier requests.        *)
AgentTurnKeepsUser == run.opener # None /\ Author(run.opener) # "user" => UserRequests(hist) \subseteq run.ctx

=============================================================================
