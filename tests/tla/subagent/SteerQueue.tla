----------------------------- MODULE SteerQueue -----------------------------
(***************************************************************************)
(* Main's messages into its subagents' running turns, for Owner.steer in   *)
(* src/core/subagent/managed_owner.zig.                                    *)
(*                                                                         *)
(* A message to a working subagent joins its running turn and waits there  *)
(* unread until the subagent's next step reads it (worker_runtime.zig      *)
(* takeSteeringBoundaryInto). The owner keeps an entry for each message    *)
(* so a replayed tool call with the same operation id gets the same answer *)
(* and is never delivered twice. An entry is "waiting" until the subagent  *)
(* reads the message, then "settled"; a turn that ends or is cancelled     *)
(* before reading settles its unread ones too.                             *)
(*                                                                         *)
(* The limit is for one moment: a subagent with Cap unread messages takes  *)
(* no more until it reads them, and settled entries never count. Entries   *)
(* are dropped only where no worker can still touch their receipts: a new  *)
(* work starts with none, and a close forgets them all. So a subagent      *)
(* keeps entries only for its current work's own messages.                 *)
(*                                                                         *)
(* Each message may name the subagent's report rule (the subagent tool's   *)
(* `report`), which decides whether a work's end owes main a report. The   *)
(* rule changes with an accepted message and with nothing else, so a       *)
(* refused one changes nothing (FXC-4561). An accepted rule holds from     *)
(* then on: the running work's end reads it. The parent's log holds the    *)
(* rule a later fx reads: each work's spawn line writes it, and each       *)
(* work's end writes the rule it ended under (child_state.zig planLines),  *)
(* so a restart keeps a rule a message changed while the subagent worked   *)
(* (FXC-4564). Owner.steer sets the rule under the owner's lock, which the *)
(* work's end also holds, so no end reads the rule between the acceptance  *)
(* and the change.                                                         *)
(*                                                                         *)
(* A message the running turn does not take waits in the host's queue for  *)
(* the subagent's next work (tool_host.zig queuePendingLocked), and no     *)
(* later message joins the turn past it. So can one sent after a work has  *)
(* ended and written its finish, while the host has not yet settled the    *)
(* subagent (held). A waiting message's rule holds from then on: while a   *)
(* work runs, that work's end writes it; while held, no line would, so the *)
(* work the message starts takes it, and a message dropped before it runs  *)
(* changes no rule (FXC-4961). A replayed call of a waiting message        *)
(* changes nothing. The driver never queues, so its runs use only the      *)
(* other actions.                                                          *)
(*                                                                         *)
(* Bug plants one defect; check.sh names the rule that must catch each.    *)
(* "today" is fx before this design: one list for every subagent, settled  *)
(* entries counted, nothing dropped until the same subagent starts again.  *)
(* "rule_first" and "rule_spawn_only" are fx before the report rule fixes: *)
(* the rule was set before the limit was checked, and only a spawn line    *)
(* wrote it. "queue_sets_idle_rule" and "replay_sets_rule" are fx before   *)
(* FXC-4961: a waiting message set the rule with no work to write it, and  *)
(* a replayed call set its rule again.                                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Children, Cap, MaxSends, Rules, Asks, Bug

\* Asks is what main's messages may ask of the rule: a rule, or "keep" for
\* none. A config that checks only the queue asks nothing, so its subagents
\* keep the default rule and its search stays small.
ASSUME "final" \in Rules /\ "never" \in Rules /\ Asks \subseteq Rules \cup {"keep"}

\* The host's waiting queue and the gap before it settles a subagent matter
\* only for the rule, so a config that asks nothing leaves them out.
RulesAsked == Asks # {"keep"}

Bugs == {"none", "today", "global_waiting", "settled_count", "off_by_one",
         "no_limit", "no_start_prune", "no_close_forget",
         "rule_first", "rule_spawn_only", "accept_keeps_rule",
         "restart_default", "queue_sets_idle_rule", "replay_sets_rule",
         "settle_drops_queued_rule"}
Ops == {"none", "start", "steer", "read", "end", "cancel", "close", "restart",
        "end_held", "queue", "replay", "drop", "settle"}
Results == {"none", "started", "accepted", "refused", "read", "ended",
            "ended_silent", "cancelled", "closed", "restarted", "queued",
            "dropped", "idle"}
\* What a message asks of the rule: one of Rules, or "keep" for none.
Requests == Rules \cup {"keep"}
\* The rule a new subagent starts with.
DefaultRule == "final"

VARIABLES
    spawned,  \* [Children -> BOOLEAN]: started at least once, so it exists
    running,  \* [Children -> BOOLEAN]: a work runs that can take messages
    held,     \* [Children -> BOOLEAN]: a work ended and wrote its finish,
              \* and the host has not settled the subagent yet
    closed,   \* [Children -> BOOLEAN]: closed for good
    waiting,  \* [Children -> Nat]: accepted, not yet read
    settled,  \* [Children -> Nat]: entries kept for replay after reading
    taken,    \* [Children -> Nat]: messages accepted during the current work
    queued,   \* [Children -> Nat]: messages waiting for the next work
    asked,    \* [Children -> SUBSET Requests]: what those messages ask
    newest,   \* [Children -> Requests]: the newest rule they name, or "keep"
    rule,     \* [Children -> Rules]: the report rule this fx holds
    logged,   \* [Children -> Rules]: the report rule the parent's log holds
    sends,    \* messages main tried, to bound the search
    last      \* the last event and its result, for the rules and traces

vars == <<spawned, running, held, closed, waiting, settled, taken, queued,
          asked, newest, rule, logged, sends, last>>
queue == <<queued, asked, newest>>

RECURSIVE SumOver(_, _)
SumOver(f, S) ==
    IF S = {} THEN 0
    ELSE LET x == CHOOSE y \in S : TRUE IN f[x] + SumOver(f, S \ {x})

Kept(c) == waiting[c] + settled[c]
AllKept == SumOver([c \in Children |-> Kept(c)], Children)
AllWaiting == SumOver(waiting, Children)

\* Whether a message to working subagent c is refused.
Full(c) ==
    CASE Bug = "today"          -> AllKept >= Cap
      [] Bug = "global_waiting" -> AllWaiting >= Cap
      [] Bug = "settled_count"  -> Kept(c) >= Cap
      [] Bug = "off_by_one"     -> waiting[c] >= Cap - 1
      [] Bug = "no_limit"       -> FALSE
      [] OTHER                  -> waiting[c] >= Cap

\* The rule subagent c holds after a message that asks for r.
Asked(c, r) == IF r = "keep" THEN rule[c] ELSE r

\* The rule c's next work runs under: the newest rule a waiting message
\* names, or else the rule c holds.
NextRule(c) == IF newest[c] = "keep" THEN rule[c] ELSE newest[c]

\* What the end of a work main started owes under rule r: a report, unless r
\* is never (reports.zig reportable).
EndResult(r) == IF r = "never" THEN "ended_silent" ELSE "ended"

\* The rule a work's end leaves in the log.
LoggedAtEnd(c) == IF Bug = "rule_spawn_only" THEN logged[c] ELSE rule[c]

\* c's queue with nothing waiting.
EmptyQueue(c) ==
    /\ queued' = [queued EXCEPT ![c] = 0]
    /\ asked' = [asked EXCEPT ![c] = {}]
    /\ newest' = [newest EXCEPT ![c] = "keep"]

Note(op, c, req, result) ==
    last' = [op |-> op, child |-> c, req |-> req, before |-> rule[c],
             result |-> result]

Init ==
    /\ spawned = [c \in Children |-> FALSE]
    /\ running = [c \in Children |-> FALSE]
    /\ held = [c \in Children |-> FALSE]
    /\ closed = [c \in Children |-> FALSE]
    /\ waiting = [c \in Children |-> 0]
    /\ settled = [c \in Children |-> 0]
    /\ taken = [c \in Children |-> 0]
    /\ queued = [c \in Children |-> 0]
    /\ asked = [c \in Children |-> {}]
    /\ newest = [c \in Children |-> "keep"]
    /\ rule = [c \in Children |-> DefaultRule]
    /\ logged = [c \in Children |-> DefaultRule]
    /\ sends = 0
    /\ last = [op |-> "none", child |-> "none", req |-> "keep",
               before |-> DefaultRule, result |-> "none"]

\* Main sends an idle subagent new work (Owner.start), under the rule its
\* message asks for. Its settled entries are dropped, as start has always
\* done. The work's spawn line writes the rule.
Start(c, r) ==
    /\ ~running[c] /\ ~held[c] /\ ~closed[c]
    /\ spawned' = [spawned EXCEPT ![c] = TRUE]
    /\ running' = [running EXCEPT ![c] = TRUE]
    /\ settled' = [settled EXCEPT ![c] = IF Bug = "no_start_prune" THEN @ ELSE 0]
    /\ taken' = [taken EXCEPT ![c] = 0]
    /\ rule' = [rule EXCEPT ![c] = Asked(c, r)]
    /\ logged' = [logged EXCEPT ![c] = Asked(c, r)]
    /\ UNCHANGED <<held, closed, waiting, sends, queue>>
    /\ Note("start", c, r, "started")

\* Main messages a working subagent (Owner.steer), under the rule its
\* message asks for. No message joins the turn past one that waits.
Steer(c, r) ==
    /\ running[c] /\ queued[c] = 0 /\ sends < MaxSends
    /\ sends' = sends + 1
    /\ UNCHANGED <<logged, held, queue>>
    /\ IF Full(c)
          THEN /\ rule' = IF Bug = "rule_first" THEN [rule EXCEPT ![c] = Asked(c, r)]
                          ELSE rule
               /\ UNCHANGED <<spawned, running, closed, waiting, settled, taken>>
               /\ Note("steer", c, r, "refused")
          ELSE /\ waiting' = [waiting EXCEPT ![c] = @ + 1]
               /\ taken' = [taken EXCEPT ![c] = @ + 1]
               /\ rule' = IF Bug = "accept_keeps_rule" THEN rule
                          ELSE [rule EXCEPT ![c] = Asked(c, r)]
               /\ UNCHANGED <<spawned, running, closed, settled>>
               /\ Note("steer", c, r, "accepted")

\* The subagent's next step reads every waiting message.
Read(c) ==
    /\ running[c] /\ waiting[c] > 0
    /\ settled' = [settled EXCEPT ![c] = @ + waiting[c]]
    /\ waiting' = [waiting EXCEPT ![c] = 0]
    /\ UNCHANGED <<spawned, running, held, closed, taken, queue, rule, logged, sends>>
    /\ Note("read", c, "keep", "read")

\* The work ends on its own; its last step reads any waiting message first.
\* It owes a report under the rule it ends with, and its finish line writes
\* that rule. Nothing waits for the next work, and the host settles the
\* subagent at once.
End(c) ==
    /\ running[c] /\ waiting[c] = 0 /\ queued[c] = 0
    /\ running' = [running EXCEPT ![c] = FALSE]
    /\ logged' = [logged EXCEPT ![c] = LoggedAtEnd(c)]
    /\ UNCHANGED <<spawned, held, closed, waiting, settled, taken, queue, rule, sends>>
    /\ Note("end", c, "keep", EndResult(rule[c]))

\* The same end, which the host has yet to settle (tool_host.zig workEnded:
\* the finish is written, and the subagent still counts as working).
EndHeld(c) ==
    /\ RulesAsked /\ running[c] /\ waiting[c] = 0
    /\ running' = [running EXCEPT ![c] = FALSE]
    /\ held' = [held EXCEPT ![c] = TRUE]
    /\ logged' = [logged EXCEPT ![c] = LoggedAtEnd(c)]
    /\ UNCHANGED <<spawned, closed, waiting, settled, taken, queue, rule, sends>>
    /\ Note("end_held", c, "keep", EndResult(rule[c]))

\* Main or the user stops the work; unread messages settle as not applied,
\* and the messages waiting for the next work are dropped. A stopped work
\* owes no report, and its finish line writes the rule too.
Cancel(c) ==
    /\ running[c]
    /\ running' = [running EXCEPT ![c] = FALSE]
    /\ settled' = [settled EXCEPT ![c] = @ + waiting[c]]
    /\ waiting' = [waiting EXCEPT ![c] = 0]
    /\ logged' = [logged EXCEPT ![c] = LoggedAtEnd(c)]
    /\ EmptyQueue(c)
    /\ UNCHANGED <<spawned, held, closed, taken, rule, sends>>
    /\ Note("cancel", c, "keep", "cancelled")

\* Main closes an idle subagent for good; the close settles once nothing
\* of it runs (tool_host.zig settleClose). One never started doesn't exist.
Close(c) ==
    /\ spawned[c] /\ ~running[c] /\ ~held[c] /\ ~closed[c]
    /\ closed' = [closed EXCEPT ![c] = TRUE]
    /\ settled' = [settled EXCEPT ![c] =
                     IF Bug \in {"today", "no_close_forget"} THEN @ ELSE 0]
    /\ UNCHANGED <<spawned, running, held, waiting, taken, queue, rule, logged, sends>>
    /\ Note("close", c, "keep", "closed")

\* A message the busy subagent's turn does not take waits for its next work
\* (tool_host.zig queuePendingLocked), under the rule it asks for. While a
\* work runs, that work's end writes the rule; while held, only the next
\* work's spawn line does.
Queue(c, r) ==
    /\ RulesAsked
    /\ running[c] \/ held[c]
    /\ queued[c] < Cap /\ sends < MaxSends
    /\ sends' = sends + 1
    /\ queued' = [queued EXCEPT ![c] = @ + 1]
    /\ asked' = [asked EXCEPT ![c] = @ \cup {r}]
    /\ newest' = [newest EXCEPT ![c] = IF r = "keep" THEN @ ELSE r]
    /\ rule' = IF running[c] \/ Bug = "queue_sets_idle_rule"
                  THEN [rule EXCEPT ![c] = Asked(c, r)]
                  ELSE rule
    /\ UNCHANGED <<spawned, running, held, closed, waiting, settled, taken, logged>>
    /\ Note("queue", c, r, "queued")

\* Main's call of a message that still waits comes again, as a retry sends
\* it: it is queued once, and changes nothing.
Replay(c, r) ==
    /\ r \in asked[c]
    /\ rule' = IF Bug = "replay_sets_rule" THEN [rule EXCEPT ![c] = Asked(c, r)]
               ELSE rule
    /\ UNCHANGED <<spawned, running, held, closed, waiting, settled, taken,
                   queue, logged, sends>>
    /\ Note("replay", c, r, "queued")

\* Main's or the user's stop while held drops the waiting messages.
Drop(c) ==
    /\ held[c] /\ queued[c] > 0
    /\ EmptyQueue(c)
    /\ UNCHANGED <<spawned, running, held, closed, waiting, settled, taken,
                   rule, logged, sends>>
    /\ Note("drop", c, "keep", "dropped")

\* The host settles a held subagent: the waiting messages start its next
\* work as one, under the newest rule they name, which its spawn line
\* writes; with none waiting, it is idle.
Settle(c) ==
    /\ held[c]
    /\ held' = [held EXCEPT ![c] = FALSE]
    /\ IF queued[c] = 0
          THEN /\ UNCHANGED <<spawned, running, closed, waiting, settled, taken,
                              queue, rule, logged, sends>>
               /\ Note("settle", c, "keep", "idle")
          ELSE LET next == IF Bug = "settle_drops_queued_rule" THEN rule[c]
                           ELSE NextRule(c)
               IN /\ running' = [running EXCEPT ![c] = TRUE]
                  /\ settled' = [settled EXCEPT ![c] = 0]
                  /\ taken' = [taken EXCEPT ![c] = 0]
                  /\ rule' = [rule EXCEPT ![c] = next]
                  /\ logged' = [logged EXCEPT ![c] = next]
                  /\ EmptyQueue(c)
                  /\ UNCHANGED <<spawned, closed, waiting, sends>>
                  /\ Note("settle", c, newest[c], "started")

\* fx exits while no subagent works, and the next fx opens the session
\* (`fx ask --resume`): it reads every rule from the parent's log, and the
\* owner's entries, which only memory held, are gone.
Restart ==
    /\ \A c \in Children : ~running[c] /\ ~held[c]
    /\ rule' = IF Bug = "restart_default" THEN [c \in Children |-> DefaultRule]
               ELSE logged
    /\ settled' = [c \in Children |-> 0]
    /\ taken' = [c \in Children |-> 0]
    /\ UNCHANGED <<spawned, running, held, closed, waiting, queue, logged, sends>>
    /\ last' = [op |-> "restart", child |-> "none", req |-> "keep",
                before |-> DefaultRule, result |-> "restarted"]

Next ==
    \/ \E c \in Children :
          \/ \E r \in Asks : Start(c, r) \/ Steer(c, r) \/ Queue(c, r) \/ Replay(c, r)
          \/ Read(c) \/ End(c) \/ EndHeld(c) \/ Cancel(c) \/ Close(c)
          \/ Drop(c) \/ Settle(c)
    \/ Restart

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ Bug \in Bugs
    /\ spawned \in [Children -> BOOLEAN]
    /\ running \in [Children -> BOOLEAN]
    /\ held \in [Children -> BOOLEAN]
    /\ closed \in [Children -> BOOLEAN]
    /\ waiting \in [Children -> Nat]
    /\ settled \in [Children -> Nat]
    /\ taken \in [Children -> Nat]
    /\ queued \in [Children -> 0..Cap]
    /\ asked \in [Children -> SUBSET Requests]
    /\ newest \in [Children -> Requests]
    /\ rule \in [Children -> Rules]
    /\ logged \in [Children -> Rules]
    /\ sends \in 0..MaxSends
    /\ last.op \in Ops /\ last.result \in Results /\ last.req \in Requests

\* The limit is one moment's: a message is refused only when its subagent
\* already has Cap unread messages.
RefusedOnlyWhenFull ==
    last.result = "refused" => waiting[last.child] = Cap

\* No subagent ever holds more than Cap unread messages.
WaitingBounded == \A c \in Children : waiting[c] <= Cap

\* A subagent's entries are only its current work's own messages, so what
\* the owner keeps never grows over the session.
EntriesFromThisWork == \A c \in Children : Kept(c) <= taken[c]

\* A closed subagent holds nothing.
ClosedHoldsNothing ==
    \A c \in Children : closed[c] => waiting[c] = 0 /\ settled[c] = 0

\* A subagent with no running work has no unread message.
IdleHoldsNoUnread == \A c \in Children : ~running[c] => waiting[c] = 0

\* A refused message leaves the report rule as it was (FXC-4561).
RefusalChangesNothing ==
    last.result = "refused" => rule[last.child] = last.before

\* An accepted message's rule is the subagent's rule from then on, and the
\* work that waiting messages start runs under the newest rule they name.
AcceptedSetsRule ==
    (last.result \in {"accepted", "started"} /\ last.req # "keep")
        => rule[last.child] = last.req

\* A waiting message's rule is the rule the subagent's next work runs
\* under (FXC-4961).
QueuedRuleHolds ==
    (last.op = "queue" /\ last.req # "keep") => NextRule(last.child) = last.req

\* A replayed call of a waiting message leaves the rule as it was (FXC-4961).
ReplayChangesNothing ==
    last.op = "replay" => rule[last.child] = last.before

\* An open subagent with no work running or held has its rule in the
\* parent's log, so the next fx reads the rule this one holds (FXC-4564,
\* FXC-4961).
IdleRuleLogged ==
    \A c \in Children :
        (spawned[c] /\ ~running[c] /\ ~held[c] /\ ~closed[c]) => logged[c] = rule[c]
=============================================================================
