---------------------------- MODULE ImitatedTurn ----------------------------
(***************************************************************************)
(* What one fx turn does after a reply that went on past its end with the  *)
(* next message, as if fx had sent it. The decision is in                  *)
(* src/core/agent/runtime/imitated_turn.zig (`decide`), and the loop is in *)
(* src/core/agent/runtime/orchestrator.zig.                                *)
(*                                                                         *)
(* - Non-empty kept text (or a completed provider-executed tool call) with *)
(*   no dropped local tool call finishes cleanly with no retry.            *)
(* - Empty kept text or any dropped local tool call runs no local call:    *)
(*   - If scoped pending child work/mail exists, it finishes empty to wait *)
(*     for the real report/message.                                        *)
(*   - Otherwise it discards the attempt and retries with backoff via      *)
(*     request_recovery `.dropped` and one ephemeral guidance note. There  *)
(*     is no 3-strike cap; only the caller's cancel or retry budget (for   *)
(*     `fx ask` and its subagents) ends retries.                           *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Limits, Budgets, MaxRequests, Bug

Kinds == {"tool", "text", "imitated_text", "imitated_empty", "imitated_tool"}
Imitated == {"imitated_text", "imitated_empty", "imitated_tool"}
NeedsRecovery == {"imitated_empty", "imitated_tool"}

VARIABLES
    phase,          \* "waiting" for a reply, or "done"
    limit,          \* the turn's step limit, 0 for none
    budget,         \* retry budget in retries, 0 for unbounded (interactive)
    steps,          \* distinct model steps sent (retries stay in the same step)
    retries,        \* discarded-attempt retries taken in the current step
    sent,           \* what each request carried: "prompt", "tools", or "retry_note"
    backoff_at,     \* set of request indices sent after waiting for backoff
    replies,        \* each reply, in order
    waited_child,   \* set of reply indices where pending child work was present
    retry_num,      \* function/sequence: retries already taken before reply i
    ran,            \* reply indices whose local tool calls ran
    outcome         \* "none", "answered", "waited_child", "budget_exhausted", "step_limit"

vars == <<phase, limit, budget, steps, retries, sent, backoff_at, replies, waited_child, retry_num, ran, outcome>>

Init ==
    /\ phase = "waiting"
    /\ limit \in Limits
    /\ budget \in Budgets
    /\ steps = 1
    /\ retries = 0
    /\ sent = <<"prompt">>
    /\ backoff_at = {}
    /\ replies = <<>>
    /\ waited_child = {}
    /\ retry_num = <<>>
    /\ ran = {}
    /\ outcome = "none"

AllowsStep(n) == limit = 0 \/ n < limit
HasBudget(r) == (budget = 0 \/ r < budget) /\ (Bug # "cap_at_three" \/ r < 2)

Finish(o) ==
    /\ phase' = "done"
    /\ outcome' = o
    /\ UNCHANGED <<steps, retries, sent, backoff_at>>

RunTools ==
    /\ ran' = ran \cup {Len(sent)}
    /\ IF AllowsStep(steps) \/ Bug = "ignore_limit"
       THEN /\ steps' = steps + 1
            /\ retries' = 0
            /\ sent' = Append(sent, "tools")
            /\ phase' = "waiting"
            /\ UNCHANGED <<backoff_at, outcome>>
       ELSE Finish("step_limit")

RetryDiscarded ==
    /\ retries' = retries + 1
    /\ sent' = Append(sent, "retry_note")
    /\ backoff_at' = IF Bug = "hot_retry" THEN backoff_at ELSE backoff_at \cup {Len(sent) + 1}
    /\ phase' = "waiting"
    /\ UNCHANGED <<steps, outcome>>

ImitatedReply(k, pending_child) ==
    IF k = "imitated_tool" /\ Bug \in {"run_call", "today"}
      THEN RunTools
      ELSE /\ UNCHANGED ran
           /\ IF k = "imitated_text" /\ Bug # "retry_kept_text"
                THEN Finish("answered")
                ELSE IF pending_child /\ Bug # "retry_with_child"
                  THEN Finish("waited_child")
                  ELSE IF HasBudget(retries)
                    THEN RetryDiscarded
                    ELSE Finish("budget_exhausted")

Reply(k, pending_child) ==
    /\ phase = "waiting"
    /\ (k \notin NeedsRecovery => ~pending_child)
    /\ replies' = Append(replies, k)
    /\ retry_num' = Append(retry_num, retries)
    /\ waited_child' = IF pending_child THEN waited_child \cup {Len(sent)} ELSE waited_child
    /\ UNCHANGED <<limit, budget>>
    /\ IF k \in Imitated THEN ImitatedReply(k, pending_child)
       ELSE IF k = "tool" THEN RunTools ELSE Finish("answered") /\ UNCHANGED ran

Next ==
    \/ (\E k \in Kinds, pending_child \in BOOLEAN : Reply(k, pending_child))
    \/ (phase = "done" /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

Bounded == Len(sent) <= MaxRequests

-----------------------------------------------------------------------------

TypeOK ==
    /\ phase \in {"waiting", "done"}
    /\ limit \in Limits
    /\ budget \in Budgets
    /\ steps \in Nat
    /\ retries \in Nat
    /\ sent \in Seq({"prompt", "tools", "retry_note"})
    /\ backoff_at \subseteq 1..Len(sent)
    /\ replies \in Seq(Kinds)
    /\ waited_child \subseteq 1..Len(replies)
    /\ Len(retry_num) = Len(replies)
    /\ ran \subseteq 1..Len(replies)
    /\ outcome \in {"none", "answered", "waited_child", "budget_exhausted", "step_limit"}

ImitatedCallNeverRuns == \A i \in ran : replies[i] \notin Imitated

KeptTextFinishesCleanly ==
    \A i \in 1..Len(replies) :
        replies[i] = "imitated_text" => (i = Len(replies) /\ phase = "done" /\ outcome = "answered")

EmptyWithChildWaits ==
    \A i \in 1..Len(replies) :
        (replies[i] \in NeedsRecovery /\ i \in waited_child) =>
            (i = Len(replies) /\ phase = "done" /\ outcome = "waited_child")

NoThreeStrikeCap ==
    \A i \in 1..Len(replies) :
        (replies[i] \in NeedsRecovery /\ i \notin waited_child /\ (budget = 0 \/ retry_num[i] < budget)) =>
            (Len(sent) > i /\ sent[i + 1] = "retry_note")

RetryUsesBackoff ==
    \A i \in 2..Len(sent) : sent[i] = "retry_note" => i \in backoff_at

StepsBounded == limit # 0 => steps <= limit
=============================================================================
