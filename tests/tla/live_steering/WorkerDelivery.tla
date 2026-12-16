--------------------------- MODULE WorkerDelivery ---------------------------
(***************************************************************************)
(* Live steering v2, the worker's side of a correction: what the worker    *)
(* does with each `post` live steering makes (WorkerRuntime.postCorrection *)
(* in src/core/agent/worker_runtime.zig, the request accounting in         *)
(* src/core/agent/correction_delivery.zig, and the framing in              *)
(* src/core/agent/runtime/execution_memory.zig correctionMessages).        *)
(*                                                                         *)
(* The host posts corrections 1..N in the order live steering decided      *)
(* (LiveSteering.tla OrderKept), and a subagent can post one report. Both  *)
(* wait in the worker's one queue. The worker goes on as it would without  *)
(* them: it sends model requests, runs tools, and ends turns. It takes     *)
(* what waits only at a step boundary, where no tool call is open, or as   *)
(* the prompt of a new turn when it is idle, and frames each correction    *)
(* with fx's note that tells the model to recheck its work. A model        *)
(* request that may reach the provider carries every correction the turn   *)
(* took that no response confirmed yet, and the worker reports `taken`     *)
(* with that request's id; the first response byte confirms them all, and  *)
(* the worker reports `confirmed`. A request the client withdraws, which   *)
(* never reached the provider, gives its corrections back to the next one. *)
(* The worker keeps at most one report of each kind per correction, the    *)
(* latest, so its reports need no allocation and stay bounded; the host    *)
(* takes them all at once and feeds them to live steering's onTaken and    *)
(* onConfirmed, taken before confirmed.                                    *)
(*                                                                         *)
(* `context` is what the model sees, in order, across turns:               *)
(*   turn    a turn starts                                                 *)
(*   user    a correction, by its input id                                 *)
(*   child   the subagent's report, framed as its own                      *)
(*   note    fx's note that the corrections near it came during the work   *)
(*   call    a tool call, by id; result  the tool's result, by the same id *)
(*                                                                         *)
(* Design:                                                                 *)
(*   "a"   report taken at a request's first byte, confirmed at its first  *)
(*         response byte (the design)                                      *)
(*   "b"   report taken and confirmed together when the request goes out   *)
(*         (rejected: confirms what the model may never get)               *)
(*   "v1"  today's steering path for a correction: it cancels a model      *)
(*         stream or asks a running tool to return (current)               *)
(*                                                                         *)
(* Faults = FALSE leaves out a withdrawn or failed request, for the ideal  *)
(* simulation.                                                             *)
(*                                                                         *)
(* Bug plants one defect for check.sh:                                     *)
(*   "retake_new_only"     a retry reports only corrections no earlier     *)
(*                         request carried                                 *)
(*   "report_history"      a request reports every correction in context   *)
(*   "confirm_inflight"    a confirm reports only the latest request's     *)
(*                         corrections, not earlier unconfirmed ones       *)
(*   "withdraw_drops"      a withdrawn request's corrections are forgotten *)
(*   "finish_drops_queue"  a turn's end drops what waits                   *)
(*   "take_mid_tool"       a boundary takes corrections while a tool runs  *)
(*   "double_take"         a take leaves what it took in the queue         *)
(*   "no_note"             a correction comes without fx's note            *)
(*   "mail_reported"       the subagent's report is reported as taken      *)
(*   "tool_waits"          a tool starts only once nothing waits           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS N, MaxRequests, MaxTools, MaxTurns, Design, Faults, Bug

Inputs == 1..N
\* The subagent's report, which is not an input of live steering.
Report == N + 1

Entry(k, id) == [k |-> k, id |-> id]

Phases == {"none", "boundary", "resend", "request", "stream", "tool", "final"}
Stages == {"none", "posted", "taken", "confirmed"}

VARIABLES
    nextPost,     \* the next correction the host posts
    mailed,       \* the subagent posted its report
    queue,        \* what waits in the worker, in order
    turn,         \* "idle" or "run"
    phase,        \* where the running turn is
    context,      \* what the model sees, in order
    unsent,       \* corrections taken that no request carried yet
    inflight,     \* corrections the latest request carries
    unconfirmed,  \* corrections of earlier requests with no response byte
    req,          \* the latest request's id
    pending,      \* the reports that wait for the host, per correction
    pendReq,      \* the request those reports name
    stage,        \* what live steering knows of each correction
    hostReq,      \* the request live steering last heard took it
    hostErr,      \* live steering refused a report
    answered,     \* corrections a response byte came back for
    interrupts,   \* cancels and tool yields a correction caused
    tools,
    turns,
    act

vars == <<nextPost, mailed, queue, turn, phase, context, unsent, inflight,
          unconfirmed, req, pending, pendReq, stage, hostReq, hostErr, answered,
          interrupts, tools, turns, act>>

Ids(q) == {q[k].id : k \in {k \in 1..Len(q) : q[k].k = "user"}}

RECURSIVE Sorted(_)
Sorted(S) ==
    IF S = {} THEN << >>
    ELSE LET m == CHOOSE x \in S : \A y \in S : x <= y
         IN <<m>> \o Sorted(S \ {m})

Posted == Inputs \cup {Report}

\* The worker notes a report of kind `e` about request `r` for each of `S`.
\* A taken report replaces any earlier one; a confirm keeps the taken one
\* that waits.
Note(e, S, r) ==
    /\ pending' = [i \in Posted |-> IF i \in S THEN (IF e = "taken" THEN {"taken"} ELSE pending[i] \cup {e})
                                  ELSE pending[i]]
    /\ pendReq' = [i \in Posted |-> IF i \in S THEN r ELSE pendReq[i]]

\* What a boundary adds to the context for the messages `q` it takes: each
\* in its own frame, and fx's note before the first correction.
RECURSIVE Framed(_, _)
Framed(q, noted) ==
    IF q = << >> THEN << >>
    ELSE LET e == Head(q) IN
         IF e.k = "user" /\ ~noted /\ Bug # "no_note"
         THEN <<Entry("note", 0), e>> \o Framed(Tail(q), TRUE)
         ELSE <<e>> \o Framed(Tail(q), noted)

\* What the worker reports as taken: the corrections a take added.
Taking(q) ==
    IF Bug = "mail_reported"
    THEN Ids(q) \cup {q[k].id : k \in {k \in 1..Len(q) : q[k].k = "child"}}
    ELSE Ids(q)

TypeOK ==
    /\ nextPost \in 1..N + 1
    /\ turn \in {"idle", "run"}
    /\ phase \in Phases
    /\ unsent \subseteq Inputs \cup {Report}
    /\ inflight \subseteq Inputs \cup {Report}
    /\ unconfirmed \subseteq Inputs \cup {Report}
    /\ stage \in [Inputs -> Stages]
    /\ hostErr \in BOOLEAN

Init ==
    /\ nextPost = 1
    /\ mailed = FALSE
    /\ queue = << >>
    /\ turn = "idle"
    /\ phase = "none"
    /\ context = << >>
    /\ unsent = {}
    /\ inflight = {}
    /\ unconfirmed = {}
    /\ req = 0
    /\ pending = [i \in Posted |-> {}]
    /\ pendReq = [i \in Posted |-> 0]
    /\ stage = [i \in Inputs |-> "none"]
    /\ hostReq = [i \in Inputs |-> 0]
    /\ hostErr = FALSE
    /\ answered = {}
    /\ interrupts = 0
    /\ tools = 0
    /\ turns = 0
    /\ act = "Init"

-----------------------------------------------------------------------------
(* The host and the subagent *)

\* Live steering posts the next correction. v1 would stop the stream or ask
\* the running tool to return so the turn takes it at once.
Post ==
    /\ nextPost <= N
    /\ queue' = Append(queue, Entry("user", nextPost))
    /\ stage' = [stage EXCEPT ![nextPost] = "posted"]
    /\ nextPost' = nextPost + 1
    /\ interrupts' = IF Design = "v1" /\ turn = "run" /\ phase \in {"request", "stream", "tool"}
                     THEN interrupts + 1 ELSE interrupts
    /\ act' = "Post"
    /\ UNCHANGED <<mailed, turn, phase, context, unsent, inflight, unconfirmed,
                   req, pending, pendReq, hostReq, hostErr, answered, tools, turns>>

Mail ==
    /\ ~mailed
    /\ queue' = Append(queue, Entry("child", Report))
    /\ mailed' = TRUE
    /\ act' = "Mail"
    /\ UNCHANGED <<nextPost, turn, phase, context, unsent, inflight, unconfirmed,
                   req, pending, pendReq, stage, hostReq, hostErr, answered, interrupts,
                   tools, turns>>

\* The host takes every report that waits and feeds each to live steering
\* (live_steering.zig onTaken, onConfirmed), taken before confirmed: a taken
\* input must be posted or taken, and a confirm must name the request that
\* last took it. A report about any other input is refused.
TakenOk(i) == i \in Inputs /\ stage[i] \in {"posted", "taken"}
ConfirmOk(i, r) == i \in Inputs /\ stage[i] = "taken" /\ hostReq[i] = r

HostReads ==
    /\ \E i \in Posted : pending[i] # {}
    /\ LET due == {i \in Posted : pending[i] # {}}
           took == {i \in due : "taken" \in pending[i]}
           afterTake(i) == IF i \in took THEN "taken" ELSE stage[i]
           ok(i) ==
               /\ (i \in took => TakenOk(i))
               /\ ("confirmed" \in pending[i] =>
                      i \in Inputs /\ afterTake(i) = "taken"
                      /\ (IF i \in took THEN pendReq[i] ELSE hostReq[i]) = pendReq[i])
       IN /\ hostErr' = (hostErr \/ \E i \in due : ~ok(i))
          /\ stage' = [i \in Inputs |->
                         IF i \in due /\ ok(i)
                         THEN (IF "confirmed" \in pending[i] THEN "confirmed" ELSE "taken")
                         ELSE stage[i]]
          /\ hostReq' = [i \in Inputs |-> IF i \in took /\ ok(i) THEN pendReq[i] ELSE hostReq[i]]
    /\ pending' = [i \in Posted |-> {}]
    /\ act' = "HostReads"
    /\ UNCHANGED <<nextPost, mailed, queue, turn, phase, context, unsent, inflight,
                   unconfirmed, req, pendReq, answered, interrupts, tools, turns>>

-----------------------------------------------------------------------------
(* The worker, which goes on whatever waits *)

\* An idle worker starts a turn with the oldest message as its prompt. A
\* correction there starts follow-up work, with fx's note after it.
StartTurn ==
    /\ turn = "idle" /\ queue # << >> /\ turns < MaxTurns
    /\ LET head == Head(queue) IN
       /\ context' = context \o <<Entry("turn", turns + 1), head>>
                     \o (IF head.k = "user" /\ Bug # "no_note" THEN <<Entry("note", 0)>> ELSE << >>)
       /\ unsent' = unsent \cup Taking(<<head>>)
    /\ queue' = Tail(queue)
    /\ turn' = "run"
    /\ phase' = "boundary"
    /\ turns' = turns + 1
    /\ act' = "StartTurn"
    /\ UNCHANGED <<nextPost, mailed, inflight, unconfirmed, req, pending, pendReq, stage,
                   hostReq, hostErr, answered, interrupts, tools>>

\* A step boundary takes everything that waits, in order. At the turn's last
\* boundary it keeps the turn going.
Take ==
    /\ turn = "run" /\ queue # << >>
    /\ phase \in {"boundary", "final"} \/ (Bug = "take_mid_tool" /\ phase = "tool")
    /\ context' = context \o Framed(queue, FALSE)
    /\ unsent' = unsent \cup Taking(queue)
    /\ queue' = IF Bug = "double_take" THEN queue ELSE << >>
    /\ phase' = IF phase = "final" THEN "boundary" ELSE phase
    /\ act' = "Take"
    /\ UNCHANGED <<nextPost, mailed, turn, inflight, unconfirmed, req, pending, pendReq,
                   stage, hostReq, hostErr, answered, interrupts, tools, turns>>

\* A request is about to send its first byte (WorkerRuntime.deliverModelRequest).
\* It carries every correction the turn took that no response confirmed.
Deliver ==
    /\ turn = "run" /\ phase \in {"boundary", "resend"} /\ req < MaxRequests
    /\ LET carried == unsent \cup inflight \cup unconfirmed
           reported == CASE Bug = "retake_new_only" -> unsent
                         [] Bug = "report_history" -> carried \cup Ids(context)
                         [] OTHER -> carried
       IN IF Design = "b"
          THEN /\ pending' = [i \in Posted |-> IF i \in reported THEN {"taken", "confirmed"} ELSE pending[i]]
               /\ pendReq' = [i \in Posted |-> IF i \in reported THEN req + 1 ELSE pendReq[i]]
          ELSE Note("taken", reported, req + 1)
    /\ req' = req + 1
    /\ unconfirmed' = unconfirmed \cup inflight
    /\ inflight' = unsent
    /\ unsent' = {}
    /\ phase' = "request"
    /\ act' = "Deliver"
    /\ UNCHANGED <<nextPost, mailed, queue, turn, context, stage, hostReq, hostErr,
                   answered, interrupts, tools, turns>>

\* The client judged the request never reached the provider and sends it
\* again (WorkerRuntime.withdrawModelRequest).
Withdraw ==
    /\ Faults /\ phase = "request"
    /\ unsent' = IF Bug = "withdraw_drops" THEN unsent ELSE unsent \cup inflight
    /\ inflight' = {}
    /\ phase' = "resend"
    /\ act' = "Withdraw"
    /\ UNCHANGED <<nextPost, mailed, queue, turn, context, unconfirmed, req, pending, pendReq,
                   stage, hostReq, hostErr, answered, interrupts, tools, turns>>

\* The request failed with no response byte, perhaps after it reached the
\* provider, and the turn retries it.
Fail ==
    /\ Faults /\ phase = "request"
    /\ phase' = "resend"
    /\ act' = "Fail"
    /\ UNCHANGED <<nextPost, mailed, queue, turn, context, unsent, inflight,
                   unconfirmed, req, pending, pendReq, stage, hostReq, hostErr, answered,
                   interrupts, tools, turns>>

\* A response byte came back (WorkerRuntime.confirmModelRequest).
Confirm ==
    /\ phase = "request"
    /\ LET got == inflight \cup unconfirmed
           reported == IF Bug = "confirm_inflight" THEN inflight ELSE got
       IN /\ answered' = answered \cup got
          /\ IF Design = "b" THEN UNCHANGED <<pending, pendReq>> ELSE Note("confirmed", reported, req)
    /\ inflight' = {}
    /\ unconfirmed' = {}
    /\ phase' = "stream"
    /\ act' = "Confirm"
    /\ UNCHANGED <<nextPost, mailed, queue, turn, context, unsent, req, stage,
                   hostReq, hostErr, interrupts, tools, turns>>

ToolCall ==
    /\ phase = "stream" /\ tools < MaxTools
    /\ Bug = "tool_waits" => queue = << >>
    /\ tools' = tools + 1
    /\ context' = Append(context, Entry("call", tools + 1))
    /\ phase' = "tool"
    /\ act' = "ToolCall"
    /\ UNCHANGED <<nextPost, mailed, queue, turn, unsent, inflight, unconfirmed,
                   req, pending, pendReq, stage, hostReq, hostErr, answered, interrupts, turns>>

\* The tool finishes, such as the SQLite edit, and its result joins the turn.
ToolEnds ==
    /\ phase = "tool"
    /\ context' = Append(context, Entry("result", tools))
    /\ phase' = "boundary"
    /\ act' = "ToolEnds"
    /\ UNCHANGED <<nextPost, mailed, queue, turn, unsent, inflight, unconfirmed,
                   req, pending, pendReq, stage, hostReq, hostErr, answered, interrupts,
                   tools, turns>>

Reply ==
    /\ phase = "stream"
    /\ phase' = "final"
    /\ act' = "Reply"
    /\ UNCHANGED <<nextPost, mailed, queue, turn, context, unsent, inflight,
                   unconfirmed, req, pending, pendReq, stage, hostReq, hostErr, answered,
                   interrupts, tools, turns>>

\* The turn ends. What came after its last boundary waits for the next turn
\* (WorkerRuntime.finishProcessing).
Finish ==
    /\ turn = "run" /\ phase = "final"
    /\ turn' = "idle"
    /\ phase' = "none"
    /\ queue' = IF Bug = "finish_drops_queue" THEN << >> ELSE queue
    /\ act' = "Finish"
    /\ UNCHANGED <<nextPost, mailed, context, unsent, inflight, unconfirmed, req,
                   pending, pendReq, stage, hostReq, hostErr, answered, interrupts, tools, turns>>

Next ==
    \/ Post \/ Mail \/ HostReads
    \/ StartTurn \/ Take \/ Deliver \/ Withdraw \/ Fail \/ Confirm
    \/ ToolCall \/ ToolEnds \/ Reply \/ Finish

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules *)

\* A correction never stops the model or a tool.
NeverInterrupts == interrupts = 0

\* Steering never holds the worker: whenever the model can call a tool, it can.
WorkNeverWaits == (phase = "stream" /\ tools < MaxTools) => ENABLED ToolCall

\* Live steering accepts every report the worker makes.
HostAccepts == ~hostErr

\* Live steering hears a correction confirmed only once a response byte came
\* back for a request that carried it.
NoFalseConfirm == \A i \in Inputs : stage[i] = "confirmed" => i \in answered

\* Every correction a response byte answered is confirmed, or its report is
\* on its way.
Settled ==
    \A i \in answered \cap Inputs :
        stage[i] = "confirmed" \/ "confirmed" \in pending[i]

Count(i) == Cardinality({k \in 1..Len(context) : context[k] = Entry("user", i)})

\* The model sees each correction once, however many requests carry it.
OnceInContext == \A i \in Inputs : Count(i) <= 1

\* The model sees corrections in the order the person sent them.
OrderKept ==
    \A a, b \in 1..Len(context) :
        (a < b /\ context[a].k = "user" /\ context[b].k = "user") => context[a].id < context[b].id

\* A tool's result follows its call with nothing between them: a correction
\* never splits a call from its result, and the result keeps the call's id.
CallsPaired ==
    \A k \in 1..Len(context) :
        (context[k].k = "call" /\ k < Len(context)) => context[k + 1] = Entry("result", context[k].id)

\* fx's note sits beside every correction, with only other messages of the
\* same take between them.
Noted ==
    \A k \in 1..Len(context) : context[k].k = "user" =>
        \E j \in 1..Len(context) :
            /\ context[j].k = "note"
            /\ \A m \in (IF j < k THEN j + 1 .. k - 1 ELSE k + 1 .. j - 1) : context[m].k \in {"user", "child"}

\* No posted correction is lost: it waits, or the model has it.
NothingLost ==
    \A i \in 1..nextPost - 1 : (\E k \in 1..Len(queue) : queue[k] = Entry("user", i)) \/ Count(i) = 1

\* Every correction in context that no response answered yet is due to be
\* reported with the next request.
DeliveryTracked ==
    \A i \in Inputs : (Count(i) = 1 /\ i \notin answered) => i \in unsent \cup inflight \cup unconfirmed
=============================================================================
