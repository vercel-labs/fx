---------------------------- MODULE LiveSteering ----------------------------
(***************************************************************************)
(* Live steering v2: what fx does with each message a person sends while   *)
(* the main agent works (src/core/live_steering/live_steering.zig).        *)
(*                                                                         *)
(* The person sends inputs 1..N in order. Each gets a receipt at once, then *)
(* the host's submit checks, then a Fast Talker request while one is free, *)
(* or straight to the worker with a notice when none is. The Talker answers *)
(* with a status (shown only), a redirect (shown, then posted to the       *)
(* worker), or a question (asked; only an answer posts it), or it fails    *)
(* (a notice, then a post). Posts keep the order of the instructions, and  *)
(* an answer counts as new input at the time it comes. An open question    *)
(* never holds a later input back. A withdrawal, a refusal, a dismissal,   *)
(* and a cancel end an input, and a late reply or answer changes nothing.  *)
(* A close saves the inputs the worker has not received, and a restart     *)
(* restores them once.                                                     *)
(*                                                                         *)
(* The worker is an actor of its own: it thinks and runs tools whatever    *)
(* steering does, since no event reports a tool and no effect holds one.   *)
(*                                                                         *)
(* `out` and `err` are the decision of the last step, which the driver     *)
(* compares with the module's (tests/tla/drivers/live_steering/driver.ts). *)
(*                                                                         *)
(* Faults = FALSE leaves out every step where something goes wrong or is  *)
(* taken back: a refusal, a withdrawal, a Talker or post failure, a        *)
(* dismissal, a cancel, and a close, for check.sh's ideal simulation.      *)
(*                                                                         *)
(* Bug plants one defect for check.sh:                                     *)
(*   "tool_waits_for_talker"  a tool starts only once no Talker request is *)
(*                            out                                          *)
(*   "late_reply_posts"       a late Talker reply posts its input again    *)
(*   "clarify_blocks"         an open question holds later posts back      *)
(*   "out_of_order"           a decided input posts before an earlier one  *)
(*                            is decided                                   *)
(*   "no_receipt"             an accepted input gets no receipt            *)
(*   "close_saves_handed"     a close saves inputs the worker has          *)
(*   "unbounded_talker"       every admitted input gets a Talker request   *)
(*   "status_posts"           a status reply also posts                    *)
(*   "close_saves_withdrawn"  a close saves a withdrawn input              *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS N, MaxLive, MaxTalker, MaxRestarts, Faults, Bug

Inputs == 1..N

Phases == {"none", "unchecked", "consulting", "asking", "ready", "held",
           "posted", "taken", "gone"}
Live == {"unchecked", "consulting", "asking", "ready", "held", "posted", "taken"}
\* What a close saves: the worker has not received these.
Unreceived == {"unchecked", "consulting", "asking", "ready", "held"}
Withdrawable == Unreceived
Handed == {"posted", "taken"}
Stages == {"no", "unchecked", "checked", "asking"}

VARIABLES
    phase,      \* each input's stage; "gone" once the module forgot it
    order,      \* the place of each input among the instructions
    nextOrder,
    next,       \* the next input the person sends
    posts,      \* posts that reached the worker, per input
    revoked,    \* the input ended before any post: withdrawn, refused,
                \* dismissed, cancelled, or answered by a status
    lateReply,  \* inputs whose Talker request ended in this process
    lateAnswer, \* inputs whose question closed in this process
    saved,      \* what the last close saved per input
    closed,
    restarts,
    worker,     \* "idle", "thinking", or "tool"
    act,        \* the last steering step and its input
    out,        \* the effects of the last steering step
    err         \* the error of the last steering step, or "none"

vars == <<phase, order, nextOrder, next, posts, revoked, lateReply,
          lateAnswer, saved, closed, restarts, worker, act, out, err>>
steering == <<phase, order, nextOrder, next, posts, revoked, lateReply,
              lateAnswer, saved, closed, restarts>>

Eff(kind, i) == [e |-> kind, i |-> i]

LiveCount(ph) == Cardinality({i \in Inputs : ph[i] \in Live})
Consulting(ph) == {i \in Inputs : ph[i] = "consulting"}

Blocking == IF Bug = "clarify_blocks" THEN {"unchecked", "consulting", "asking"}
            ELSE {"unchecked", "consulting"}
Blockers(ph) == {b \in Inputs : ph[b] \in Blocking}

\* The ready inputs that post now: every one sent before the first input
\* still waiting for its decision.
Due(ph, ord) ==
    {r \in Inputs : ph[r] = "ready"
        /\ (Bug = "out_of_order" \/ \A b \in Blockers(ph) : ord[b] > ord[r])}

RECURSIVE Sorted(_, _)
Sorted(S, ord) ==
    IF S = {} THEN << >>
    ELSE LET m == CHOOSE x \in S : \A y \in S : ord[x] <= ord[y]
         IN <<m>> \o Sorted(S \ {m}, ord)

Effects(kind, seq) == [k \in 1..Len(seq) |-> Eff(kind, seq[k])]

\* A steering step: the stages `ph`, order `ord`, and posts `ps` after the
\* event, then the posts it makes due, after the effects `before`.
SettlePosts(name, i, ph, ord, ps, before) ==
    LET due == Due(ph, ord) IN
    /\ phase' = [j \in Inputs |-> IF j \in due THEN "posted" ELSE ph[j]]
    /\ posts' = [j \in Inputs |-> IF j \in due THEN ps[j] + 1 ELSE ps[j]]
    /\ order' = ord
    /\ out' = before \o Effects("post", Sorted(due, ord))
    /\ err' = "none"
    /\ act' = [name |-> name, i |-> i]

Settle(name, i, ph, ord, before) == SettlePosts(name, i, ph, ord, posts, before)

Refused(name, i, kind) ==
    /\ out' = << >>
    /\ err' = kind
    /\ act' = [name |-> name, i |-> i]
    /\ UNCHANGED steering

Set(ph, i, value) == [ph EXCEPT ![i] = value]

TypeOK ==
    /\ phase \in [Inputs -> Phases]
    /\ order \in [Inputs -> Nat]
    /\ posts \in [Inputs -> 0..2]
    /\ revoked \in [Inputs -> BOOLEAN]
    /\ lateReply \subseteq Inputs
    /\ lateAnswer \subseteq Inputs
    /\ saved \in [Inputs -> Stages]
    /\ closed \in BOOLEAN
    /\ worker \in {"idle", "thinking", "tool"}

Init ==
    /\ phase = [i \in Inputs |-> "none"]
    /\ order = [i \in Inputs |-> 0]
    /\ nextOrder = 1
    /\ next = 1
    /\ posts = [i \in Inputs |-> 0]
    /\ revoked = [i \in Inputs |-> FALSE]
    /\ lateReply = {}
    /\ lateAnswer = {}
    /\ saved = [i \in Inputs |-> "no"]
    /\ closed = FALSE
    /\ restarts = 0
    /\ worker = "idle"
    /\ act = [name |-> "Init", i |-> 0]
    /\ out = << >>
    /\ err = "none"

-----------------------------------------------------------------------------
(* The person and the host *)

Accept ==
    /\ ~closed /\ next <= N /\ LiveCount(phase) < MaxLive
    /\ Settle("Accept", next, Set(phase, next, "unchecked"), [order EXCEPT ![next] = nextOrder],
              IF Bug = "no_receipt" THEN << >> ELSE <<Eff("receipt", next)>>)
    /\ nextOrder' = nextOrder + 1
    /\ next' = next + 1
    /\ UNCHANGED <<revoked, lateReply, lateAnswer, saved, closed, restarts, worker>>

AcceptFull ==
    /\ ~closed /\ next <= N /\ LiveCount(phase) = MaxLive
    /\ Refused("AcceptFull", next, "full")
    /\ UNCHANGED worker

Admit(i) ==
    /\ ~closed /\ phase[i] = "unchecked"
    /\ IF Cardinality(Consulting(phase)) < MaxTalker \/ Bug = "unbounded_talker"
       THEN Settle("Admit", i, Set(phase, i, "consulting"), order, <<Eff("consult", i)>>)
       ELSE Settle("Admit", i, Set(phase, i, "ready"), order, <<Eff("notice", i)>>)
    /\ UNCHANGED <<nextOrder, next, revoked, lateReply, lateAnswer, saved, closed, restarts, worker>>

Refuse(i) ==
    /\ Faults
    /\ ~closed /\ phase[i] = "unchecked"
    /\ Settle("Refuse", i, Set(phase, i, "gone"), order, << >>)
    /\ revoked' = [revoked EXCEPT ![i] = TRUE]
    /\ UNCHANGED <<nextOrder, next, lateReply, lateAnswer, saved, closed, restarts, worker>>

Withdraw(i) ==
    /\ Faults
    /\ ~closed /\ phase[i] \in Withdrawable
    /\ Settle("Withdraw", i, Set(phase, i, "gone"), order, << >>)
    /\ revoked' = [revoked EXCEPT ![i] = TRUE]
    /\ lateReply' = IF phase[i] = "consulting" THEN lateReply \cup {i} ELSE lateReply
    /\ lateAnswer' = IF phase[i] = "asking" THEN lateAnswer \cup {i} ELSE lateAnswer
    /\ UNCHANGED <<nextOrder, next, saved, closed, restarts, worker>>

WithdrawHanded(i) ==
    /\ ~closed /\ phase[i] \in Handed
    /\ Refused("WithdrawHanded", i, "already_posted")
    /\ UNCHANGED worker

\* The Talker's reply or failure for input i, as the provider adapter read it.
Reply(name, i, ph, effects) ==
    /\ ~closed /\ phase[i] = "consulting"
    /\ Settle(name, i, ph, order, effects)
    /\ lateReply' = lateReply \cup {i}
    /\ UNCHANGED <<nextOrder, next, lateAnswer, saved, closed, restarts, worker>>

Status(i) ==
    /\ Reply("Status", i, Set(phase, i, IF Bug = "status_posts" THEN "ready" ELSE "gone"), <<Eff("show", i)>>)
    /\ revoked' = [revoked EXCEPT ![i] = TRUE]

Redirect(i) == Reply("Redirect", i, Set(phase, i, "ready"), <<Eff("show", i)>>) /\ UNCHANGED revoked
Clarify(i) == Reply("Clarify", i, Set(phase, i, "asking"), <<Eff("ask", i)>>) /\ UNCHANGED revoked
Fail(i) == Faults /\ Reply("Fail", i, Set(phase, i, "ready"), <<Eff("notice", i)>>) /\ UNCHANGED revoked

Answer(i) ==
    /\ ~closed /\ phase[i] = "asking"
    /\ Settle("Answer", i, Set(phase, i, "ready"), [order EXCEPT ![i] = nextOrder], << >>)
    /\ nextOrder' = nextOrder + 1
    /\ lateAnswer' = lateAnswer \cup {i}
    /\ UNCHANGED <<next, revoked, lateReply, saved, closed, restarts, worker>>

Dismiss(i) ==
    /\ Faults
    /\ ~closed /\ phase[i] = "asking"
    /\ Settle("Dismiss", i, Set(phase, i, "gone"), order, << >>)
    /\ revoked' = [revoked EXCEPT ![i] = TRUE]
    /\ lateAnswer' = lateAnswer \cup {i}
    /\ UNCHANGED <<nextOrder, next, lateReply, saved, closed, restarts, worker>>

\* The post did not reach the worker, so it does not count.
PostFails(i) ==
    /\ Faults
    /\ ~closed /\ phase[i] = "posted"
    /\ SettlePosts("PostFails", i, Set(phase, i, "held"), order, [posts EXCEPT ![i] = @ - 1], <<Eff("notice", i)>>)
    /\ UNCHANGED <<nextOrder, next, revoked, lateReply, lateAnswer, saved, closed, restarts, worker>>

Take(i) ==
    /\ ~closed /\ phase[i] = "posted"
    /\ Settle("Take", i, Set(phase, i, "taken"), order, << >>)
    /\ UNCHANGED <<nextOrder, next, revoked, lateReply, lateAnswer, saved, closed, restarts, worker>>

Confirm(i) ==
    /\ ~closed /\ phase[i] = "taken"
    /\ Settle("Confirm", i, Set(phase, i, "gone"), order, << >>)
    /\ UNCHANGED <<nextOrder, next, revoked, lateReply, lateAnswer, saved, closed, restarts, worker>>

LateReply(i) ==
    /\ ~closed /\ i \in lateReply
    /\ IF Bug = "late_reply_posts" /\ posts[i] > 0
       THEN /\ posts' = [posts EXCEPT ![i] = @ + 1]
            /\ out' = <<Eff("post", i)>>
            /\ err' = "none"
            /\ act' = [name |-> "LateReply", i |-> i]
            /\ UNCHANGED <<phase, order, nextOrder, next, revoked, lateReply, lateAnswer, saved, closed, restarts>>
       ELSE Refused("LateReply", i, "stale")
    /\ UNCHANGED worker

LateAnswer(i) ==
    /\ ~closed /\ i \in lateAnswer /\ phase[i] # "asking"
    /\ Refused("LateAnswer", i, "stale")
    /\ UNCHANGED worker

Cancel ==
    /\ Faults
    /\ ~closed
    /\ Settle("Cancel", 0, [j \in Inputs |-> IF phase[j] \in Live THEN "gone" ELSE phase[j]], order,
              <<Eff("cancel_owned", 0)>>)
    /\ revoked' = [j \in Inputs |-> revoked[j] \/ phase[j] \in Unreceived]
    /\ lateReply' = lateReply \cup Consulting(phase)
    /\ lateAnswer' = lateAnswer \cup {j \in Inputs : phase[j] = "asking"}
    /\ UNCHANGED <<nextOrder, next, saved, closed, restarts, worker>>

\* The turn ends; every input stays.
Finish ==
    /\ ~closed
    /\ Settle("Finish", 0, phase, order, << >>)
    /\ UNCHANGED <<nextOrder, next, revoked, lateReply, lateAnswer, saved, closed, restarts, worker>>

StageOf(p) ==
    CASE p = "unchecked" -> "unchecked"
      [] p = "asking" -> "asking"
      [] p \in {"consulting", "ready", "held"} -> "checked"
      [] OTHER -> "no"

Saves(i) ==
    \/ phase[i] \in Unreceived
    \/ (Bug = "close_saves_handed" /\ phase[i] \in Handed)
    \/ (Bug = "close_saves_withdrawn" /\ phase[i] = "gone" /\ revoked[i])

Close ==
    /\ Faults
    /\ ~closed
    /\ LET kept == {i \in Inputs : Saves(i)} IN
       /\ saved' = [i \in Inputs |-> IF i \in kept
                                     THEN (IF phase[i] \in Unreceived THEN StageOf(phase[i]) ELSE "checked")
                                     ELSE "no"]
       /\ out' = Effects("save", Sorted(kept, order))
    /\ closed' = TRUE
    /\ err' = "none"
    /\ act' = [name |-> "Close", i |-> 0]
    /\ UNCHANGED <<phase, order, nextOrder, next, posts, revoked, lateReply, lateAnswer, restarts, worker>>

\* The effects of restoring the saved inputs one at a time, in order: an
\* open question is asked again, and a checked input posts unless an
\* unchecked one came before it.
RECURSIVE RestoreEffects(_, _)
RestoreEffects(seq, blocked) ==
    IF seq = << >> THEN << >>
    ELSE LET s == Head(seq) IN
         (CASE saved[s] = "asking" -> <<Eff("ask", s)>>
            [] saved[s] = "checked" /\ ~blocked -> <<Eff("post", s)>>
            [] OTHER -> << >>)
         \o RestoreEffects(Tail(seq), blocked \/ saved[s] = "unchecked")

\* A new fx process: Talker requests and questions of the old one are gone,
\* and the worker keeps what it took.
Restart ==
    /\ closed /\ restarts < MaxRestarts
    /\ LET kept == {i \in Inputs : saved[i] # "no"}
           ph == [i \in Inputs |->
                    CASE saved[i] = "unchecked" -> "unchecked"
                      [] saved[i] = "checked" -> "ready"
                      [] saved[i] = "asking" -> "asking"
                      [] OTHER -> IF phase[i] = "none" THEN "none" ELSE "gone"]
           due == Due(ph, order)
       IN /\ phase' = [j \in Inputs |-> IF j \in due THEN "posted" ELSE ph[j]]
          /\ posts' = [j \in Inputs |-> IF j \in due THEN posts[j] + 1 ELSE posts[j]]
          /\ out' = RestoreEffects(Sorted(kept, order), FALSE)
    /\ closed' = FALSE
    /\ restarts' = restarts + 1
    /\ lateReply' = {}
    /\ lateAnswer' = {}
    /\ saved' = [i \in Inputs |-> "no"]
    /\ err' = "none"
    /\ act' = [name |-> "Restart", i |-> 0]
    /\ UNCHANGED <<order, nextOrder, next, revoked, worker>>

-----------------------------------------------------------------------------
(* The worker, which steering never holds *)

WorkerStarts == worker = "idle" /\ worker' = "thinking" /\ UNCHANGED <<steering, act, out, err>>
ToolStarts ==
    /\ worker = "thinking"
    /\ Bug = "tool_waits_for_talker" => Consulting(phase) = {}
    /\ worker' = "tool"
    /\ UNCHANGED <<steering, act, out, err>>
ToolEnds == worker = "tool" /\ worker' = "thinking" /\ UNCHANGED <<steering, act, out, err>>
WorkerRests == worker = "thinking" /\ worker' = "idle" /\ UNCHANGED <<steering, act, out, err>>

\* The driver's graph leaves the worker out (`WorkerStarts <- NoStep` in its
\* config): no step of it reaches the module.
NoStep == FALSE

Next ==
    \/ Accept \/ AcceptFull
    \/ \E i \in Inputs :
        \/ Admit(i) \/ Refuse(i) \/ Withdraw(i) \/ WithdrawHanded(i)
        \/ Status(i) \/ Redirect(i) \/ Clarify(i) \/ Fail(i)
        \/ Answer(i) \/ Dismiss(i) \/ PostFails(i) \/ Take(i) \/ Confirm(i)
        \/ LateReply(i) \/ LateAnswer(i)
    \/ Cancel \/ Finish \/ Close \/ Restart
    \/ WorkerStarts \/ ToolStarts \/ ToolEnds \/ WorkerRests

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules *)

\* An accepted input's receipt is the first effect of its own step.
ReceiptFirst == act.name = "Accept" => (Len(out) > 0 /\ out[1] = Eff("receipt", act.i))

\* No input reaches the worker twice: not after a late reply, a failure,
\* or a restart.
PostOnce == \A i \in Inputs : posts[i] <= 1

\* Nothing sent before a posted input still waits for its decision.
OrderKept ==
    \A i, j \in Inputs :
        (phase[j] \in Handed /\ phase[i] \in {"unchecked", "consulting", "ready"})
            => order[i] > order[j]

\* A decided input waits only for an earlier input's decision, never for a
\* question, the screen, or the worker.
NothingReadyWaits ==
    \A r \in Inputs : phase[r] = "ready" =>
        \E b \in Inputs : phase[b] \in {"unchecked", "consulting"} /\ order[b] < order[r]

\* Steering never holds the worker: whenever it thinks, it can start a tool.
WorkNeverWaits == worker = "thinking" => ENABLED ToolStarts

\* An input that ended before any post never reaches the worker, also after
\* a restart.
NoRevival == \A i \in Inputs : revoked[i] => posts[i] = 0

TalkerBounded == Cardinality(Consulting(phase)) <= MaxTalker
QueueBounded == LiveCount(phase) <= MaxLive
=============================================================================
