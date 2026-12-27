----------------------------- MODULE DurableSteer -----------------------------
(***************************************************************************)
(* Where the messages a user sends to one libfx session end up.            *)
(*                                                                         *)
(* The user sends a first prompt and then steering messages. Each message  *)
(* is placed in the model's context of exactly one turn: it starts a turn  *)
(* of its own, or it joins a turn. A turn runs model requests: while one   *)
(* streams text or reasoning the turn is in `gen`, once the model streams  *)
(* a tool call's arguments it is in `args`, and while the tool runs it is  *)
(* in `tool`. These rules come from the fx CLI:                            *)
(*                                                                         *)
(* - A steer sent in `gen` cuts the reply short: the request stops and the *)
(*   turn goes on with the steer in its next request (Interrupt).          *)
(* - A steer sent in `args` or `tool` waits for the tool, then joins the   *)
(*   same turn in the request after the result. A steer waiting when a     *)
(*   reply ends continues the turn.                                        *)
(* - A cancel ends the turn. Steers that were waiting and never reached    *)
(*   the model run next, the first as a turn and the rest joining it       *)
(*   (HandBack).                                                           *)
(* - A steer sent while a turn waits to start joins that turn              *)
(*   (JoinBeforeStart). With no turn at all, it starts one.                *)
(* - Sending a message again with the same id adds nothing (Dedupe).       *)
(*                                                                         *)
(* - A steer sent while a tool batch has remaining calls moves the running  *)
(*   call to the background (wave 1) and keeps the remaining calls queued   *)
(*   in non-decreasing waves rather than skipping them (KeepRemaining).     *)
(*   Deferred calls run on the same single worker once earlier waves in     *)
(*   their batch finish or stop. The model can stop a batch or a running    *)
(*   wave-1 call while idle in `gen`, and cancelling a turn stops that      *)
(*   turn's running wave-1 call plus all queued or running deferred calls.  *)
(*                                                                         *)
(* Turns after the first start in the same delivery as the turn before     *)
(* them. A turn that waits with no worker running starts when a delivery   *)
(* takes the session (Start), so a message sent before then has not been   *)
(* seen by any worker. At a deadline the running request is cut off and   *)
(* the turn continues in the next delivery (Handoff); steers it had taken  *)
(* but not placed go into the resumed request.                             *)
(*                                                                         *)
(* Each rule has a constant. Setting one to FALSE gives the behavior libfx *)
(* had before this model, and each witness config shows the property that *)
(* rule protects then fails. `act` names each step so that                 *)
(* tests/tla/drivers/drive-steer.mjs can drive the real code along any path*)
(* of the state graph and compare every state.                             *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Steers,          \* the steering messages the user may send
    MaxTools,        \* tool calls the model may make in the session
    MaxHandoffs,     \* deadline handoffs
    MaxCancels,      \* user cancels
    Retries,         \* whether the client may send a steer again with its id
    Interrupt,       \* a steer in `gen` cuts the reply short
    HandBack,        \* a cancel hands waiting steers back to run next
    JoinBeforeStart, \* a steer sent while a turn waits to start joins it
    Dedupe,          \* a repeated id adds nothing
    MaxBatch,        \* maximum tool calls in one step (1 preserves single-call graphs)
    KeepRemaining    \* yielding keeps remaining batch calls queued instead of skipping them

ASSUME Interrupt \in BOOLEAN /\ HandBack \in BOOLEAN
ASSUME JoinBeforeStart \in BOOLEAN /\ Dedupe \in BOOLEAN /\ Retries \in BOOLEAN
ASSUME MaxBatch \in Nat /\ MaxBatch >= 1 /\ KeepRemaining \in BOOLEAN

P == "p"
Msgs == {P} \cup Steers
None == "none"
States == {"waiting", "running", "end", "cancelled"}
BgStates == {"waiting", "running", "done", "stopped", "skipped"}

VARIABLES
    sent,       \* the messages the user has sent, in order
    turns,      \* every turn in order: who owns it, its state, and the
                \* messages in its model context (for a waiting turn, the
                \* messages it will start with)
    phase,      \* what the running turn waits on: "idle", "gen", "args", "tool"
    queue,      \* steers the running turn took and has not placed yet
    worker,     \* whether a delivery holds the session
    retried,    \* steers the client sent a second time
    dup,        \* steers whose second send became a second message
    preStart,   \* steers sent while a turn waited to start
    tools,      \* tool calls so far
    handoffs,   \* deadline handoffs so far
    cancels,    \* cancels so far
    batch,      \* remaining unstarted calls in the active `tool` step
    bg,         \* yielded wave-1 calls and deferred batch calls
    bgDraining, \* whether the single worker is currently running a deferred call
    act         \* the step that led here

vars == <<sent, turns, phase, queue, worker, retried, dup, preStart, tools, handoffs, cancels, batch, bg, bgDraining, act>>

Range(s) == {s[i] : i \in DOMAIN s}

Draining(b) == \E k \in DOMAIN b : b[k].wave >= 2 /\ b[k].status = "running"

BarrierCleared(b, j) ==
    \A r \in DOMAIN b :
        (b[r].batch = b[j].batch /\ b[r].wave < b[j].wave)
            => b[r].status \in {"done", "stopped"}

NonDecreasingWaves(n) ==
    {w \in [1..n -> 2..MaxBatch] : \A i, k \in 1..n : i < k => w[i] <= w[k]}

TypeOK ==
    /\ sent \in Seq(Msgs)
    /\ \A i \in DOMAIN turns : turns[i] \in [owner: Msgs, state: States, ctx: SUBSET Msgs]
    /\ phase \in {"idle", "gen", "args", "tool"}
    /\ queue \in Seq(Steers)
    /\ worker \in BOOLEAN
    /\ retried \subseteq Steers /\ dup \subseteq Steers /\ preStart \subseteq Steers
    /\ tools \in 0..MaxTools /\ handoffs \in 0..MaxHandoffs /\ cancels \in 0..MaxCancels
    /\ batch \in 0..MaxBatch
    /\ \A j \in DOMAIN bg : bg[j] \in [turn: DOMAIN turns, batch: 1..MaxTools, wave: 1..MaxBatch, status: BgStates]
    /\ bgDraining \in BOOLEAN
    /\ act \in [name: {"Init", "Send", "Retry", "Start", "ModelText", "ToolArgs", "ToolCall",
                       "ToolNext", "ToolEnd", "ToolYield", "BgStart", "BgEnd", "ModelStop",
                       "Cancel", "Handoff"},
                m: Msgs \cup {None}]

Init ==
    /\ sent = <<>>
    /\ turns = <<>>
    /\ phase = "idle"
    /\ queue = <<>>
    /\ worker = FALSE
    /\ retried = {} /\ dup = {} /\ preStart = {}
    /\ tools = 0 /\ handoffs = 0 /\ cancels = 0
    /\ batch = 0 /\ bg = <<>> /\ bgDraining = FALSE
    /\ act = [name |-> "Init", m |-> None]

RunningAt == {i \in DOMAIN turns : turns[i].state = "running"}
WaitingAt == {i \in DOMAIN turns : turns[i].state = "waiting"}
Running == RunningAt # {}
Run == CHOOSE i \in RunningAt : TRUE
FirstWaiting == CHOOSE i \in WaitingAt : \A j \in WaitingAt : i <= j

\* The running turn's context with the steers it waited on placed in it.
Placed(t, steers) == [t EXCEPT !.ctx = t.ctx \cup Range(steers)]

\* New waiting turns for steers handed back or sent with no turn to join:
\* the first owns a turn, and the rest join it when JoinBeforeStart holds.
NewTurns(steers) ==
    IF steers = <<>> THEN <<>>
    ELSE IF JoinBeforeStart
         THEN <<[owner |-> steers[1], state |-> "waiting", ctx |-> Range(steers)]>>
         ELSE [k \in 1..Len(steers) |-> [owner |-> steers[k], state |-> "waiting", ctx |-> {steers[k]}]]

\* The running turn ends `how`; steers handed back wait after it. The next
\* waiting turn, if any, starts in the same delivery.
Finish(how, back) ==
    LET ended == [turns EXCEPT ![Run].state = how] \o NewTurns(back)
        waiting == {i \in DOMAIN ended : ended[i].state = "waiting"}
        next == CHOOSE i \in waiting : \A j \in waiting : i <= j
    IN IF waiting # {}
       THEN /\ turns' = [ended EXCEPT ![next].state = "running"]
            /\ phase' = "gen"
            /\ worker' = TRUE
       ELSE /\ turns' = ended
            /\ phase' = "idle"
            /\ worker' = FALSE

\* The user sends a message it has not sent before. The first prompt comes
\* first. A steer goes to the running turn, joins the turn waiting to start,
\* or starts a turn of its own.
Send(m) ==
    /\ m \notin Range(sent)
    /\ (m = P) = (sent = <<>>)
    /\ sent' = Append(sent, m)
    /\ IF m = P
          THEN /\ turns' = <<[owner |-> P, state |-> "waiting", ctx |-> {P}]>>
               /\ UNCHANGED <<phase, queue, preStart>>
          ELSE IF Running
          THEN /\ IF phase = "gen" /\ Interrupt
                     \* the reply stops and the next request carries m
                     THEN /\ turns' = [turns EXCEPT ![Run] = Placed(turns[Run], <<m>>)]
                          /\ UNCHANGED queue
                     ELSE /\ queue' = Append(queue, m)
                          /\ UNCHANGED turns
               /\ UNCHANGED <<phase, preStart>>
          ELSE IF WaitingAt # {}
          THEN /\ preStart' = preStart \cup {m}
               /\ turns' = IF JoinBeforeStart
                              THEN [turns EXCEPT ![FirstWaiting].ctx = @ \cup {m}]
                              ELSE turns \o NewTurns(<<m>>)
               /\ UNCHANGED <<phase, queue>>
          ELSE /\ turns' = turns \o NewTurns(<<m>>)
               /\ UNCHANGED <<phase, queue, preStart>>
    /\ UNCHANGED <<worker, retried, dup, tools, handoffs, cancels, batch, bg, bgDraining>>
    /\ act' = [name |-> "Send", m |-> m]

\* The client sends a steer again with the same id, as a retry after a lost
\* response would. Without Dedupe it becomes a second message wherever the
\* first one is placed.
Retry(m) ==
    /\ Retries
    /\ m \in Steers /\ m \in Range(sent) /\ m \notin retried
    /\ retried' = retried \cup {m}
    /\ dup' = IF Dedupe THEN dup ELSE dup \cup {m}
    /\ UNCHANGED <<sent, turns, phase, queue, worker, preStart, tools, handoffs, cancels, batch, bg, bgDraining>>
    /\ act' = [name |-> "Retry", m |-> m]

\* A delivery takes the session and starts the first waiting turn.
Start ==
    /\ ~worker
    /\ ~bgDraining
    /\ WaitingAt # {}
    /\ turns' = [turns EXCEPT ![FirstWaiting].state = "running"]
    /\ phase' = "gen"
    /\ worker' = TRUE
    /\ UNCHANGED <<sent, queue, retried, dup, preStart, tools, handoffs, cancels, batch, bg, bgDraining>>
    /\ act' = [name |-> "Start", m |-> None]

\* The model's reply ends with text. Steers waiting on it continue the
\* turn; otherwise the turn ends.
ModelText ==
    /\ phase = "gen"
    /\ ~bgDraining
    /\ IF queue # <<>>
          THEN /\ turns' = [turns EXCEPT ![Run] = Placed(turns[Run], queue)]
               /\ UNCHANGED <<phase, worker>>
          ELSE Finish("end", <<>>)
    /\ queue' = <<>>
    /\ UNCHANGED <<sent, retried, dup, preStart, tools, handoffs, cancels, batch, bg, bgDraining>>
    /\ act' = [name |-> "ModelText", m |-> None]

\* The model starts streaming a tool call's arguments.
ToolArgs ==
    /\ phase = "gen"
    /\ ~bgDraining
    /\ tools < MaxTools
    /\ phase' = "args"
    /\ UNCHANGED <<sent, turns, queue, worker, retried, dup, preStart, tools, handoffs, cancels, batch, bg, bgDraining>>
    /\ act' = [name |-> "ToolArgs", m |-> None]

\* The tool call's arguments end and the step's first tool call starts.
ToolCall ==
    /\ phase = "args"
    /\ \E k \in 1..MaxBatch : batch' = k - 1
    /\ phase' = "tool"
    /\ tools' = tools + 1
    /\ UNCHANGED <<sent, turns, queue, worker, retried, dup, preStart, handoffs, cancels, bg, bgDraining>>
    /\ act' = [name |-> "ToolCall", m |-> None]

\* The current tool call finishes without yielding and the next call in the
\* batch starts.
ToolNext ==
    /\ phase = "tool"
    /\ batch > 0
    /\ batch' = batch - 1
    /\ UNCHANGED <<sent, turns, phase, queue, worker, retried, dup, preStart, tools, handoffs, cancels, bg, bgDraining>>
    /\ act' = [name |-> "ToolNext", m |-> None]

\* The last tool call returns; the next request carries its result and every
\* steer that waited on it.
ToolEnd ==
    /\ phase = "tool"
    /\ batch = 0
    /\ turns' = [turns EXCEPT ![Run] = Placed(turns[Run], queue)]
    /\ queue' = <<>>
    /\ phase' = "gen"
    /\ UNCHANGED <<sent, worker, retried, dup, preStart, tools, handoffs, cancels, batch, bg, bgDraining>>
    /\ act' = [name |-> "ToolEnd", m |-> None]

\* Steering arrived during a tool call with remaining calls in the batch. The
\* running call stays in wave 1 while remaining calls are appended in
\* non-decreasing waves (equal waves may run in parallel, higher waves wait),
\* and queued steers join the next model request immediately.
ToolYield ==
    /\ MaxBatch > 1
    /\ phase = "tool"
    /\ batch > 0
    /\ queue # <<>>
    /\ \E w \in NonDecreasingWaves(batch) :
           LET head == <<[turn |-> Run, batch |-> tools, wave |-> 1, status |-> "running"]>>
               rest == [i \in 1..batch |-> [turn |-> Run, batch |-> tools, wave |-> w[i],
                                            status |-> IF KeepRemaining THEN "waiting" ELSE "skipped"]]
           IN bg' = bg \o head \o rest
    /\ turns' = [turns EXCEPT ![Run] = Placed(turns[Run], queue)]
    /\ queue' = <<>>
    /\ phase' = "gen"
    /\ batch' = 0
    /\ UNCHANGED <<sent, worker, retried, dup, preStart, tools, handoffs, cancels, bgDraining>>
    /\ act' = [name |-> "ToolYield", m |-> None]

\* The single worker starts a waiting deferred call once every earlier wave in
\* its batch has finished or stopped. Parallel siblings in the same batch may
\* overlap while `bgDraining` is set.
BgStart(j) ==
    /\ j \in DOMAIN bg
    /\ bg[j].wave >= 2
    /\ bg[j].status = "waiting"
    /\ BarrierCleared(bg, j)
    /\ (~Running \/ phase = "gen")
    /\ (~bgDraining \/ \A k \in DOMAIN bg : (bg[k].wave >= 2 /\ bg[k].status = "running") => bg[k].batch = bg[j].batch)
    /\ bg' = [bg EXCEPT ![j].status = "running"]
    /\ bgDraining' = TRUE
    /\ UNCHANGED <<sent, turns, phase, queue, worker, retried, dup, preStart, tools, handoffs, cancels, batch>>
    /\ act' = [name |-> "BgStart", m |-> None]

\* A running wave-1 or deferred call finishes.
BgEnd(j) ==
    /\ j \in DOMAIN bg
    /\ bg[j].status = "running"
    /\ LET nextBg == [bg EXCEPT ![j].status = "done"]
       IN /\ bg' = nextBg
          /\ bgDraining' = Draining(nextBg)
    /\ UNCHANGED <<sent, turns, phase, queue, worker, retried, dup, preStart, tools, handoffs, cancels, batch>>
    /\ act' = [name |-> "BgEnd", m |-> None]

\* The model stops either a running wave-1 call or an entire deferred batch
\* (all waiting/running wave >= 2 entries of that batch) while in `gen`.
ModelStop(j) ==
    /\ Running
    /\ phase = "gen"
    /\ ~bgDraining
    /\ j \in DOMAIN bg
    /\ bg[j].status \in {"waiting", "running"}
    /\ bg' = [k \in DOMAIN bg |->
           IF /\ bg[k].batch = bg[j].batch
              /\ bg[k].status \in {"waiting", "running"}
              /\ (bg[j].wave = 1 => bg[k].wave = 1)
              /\ (bg[j].wave >= 2 => bg[k].wave >= 2)
           THEN [bg[k] EXCEPT !.status = "stopped"]
           ELSE bg[k]]
    /\ UNCHANGED <<sent, turns, phase, queue, worker, retried, dup, preStart, tools, handoffs, cancels, batch, bgDraining>>
    /\ act' = [name |-> "ModelStop", m |-> None]

\* The user cancels the running turn. Steers it never placed run next. All
\* waiting or running deferred calls are stopped, along with any wave-1 call
\* detached by the cancelled turn.
Cancel ==
    /\ Running
    /\ cancels < MaxCancels
    /\ Finish("cancelled", IF HandBack THEN queue ELSE <<>>)
    /\ LET nextBg == [k \in DOMAIN bg |->
           IF /\ bg[k].status \in {"waiting", "running"}
              /\ (bg[k].wave >= 2 \/ bg[k].turn = Run)
           THEN [bg[k] EXCEPT !.status = "stopped"]
           ELSE bg[k]]
       IN /\ bg' = nextBg
          /\ bgDraining' = Draining(nextBg)
    /\ batch' = 0
    /\ queue' = <<>>
    /\ cancels' = cancels + 1
    /\ UNCHANGED <<sent, retried, dup, preStart, tools, handoffs>>
    /\ act' = [name |-> "Cancel", m |-> None]

\* The deadline cuts off the request in flight and the next delivery
\* continues the turn; the resumed request carries the steers it had taken.
Handoff ==
    /\ phase \in {"gen", "args"}
    /\ ~bgDraining
    /\ handoffs < MaxHandoffs
    /\ turns' = [turns EXCEPT ![Run] = Placed(turns[Run], queue)]
    /\ queue' = <<>>
    /\ phase' = "gen"
    /\ handoffs' = handoffs + 1
    /\ UNCHANGED <<sent, worker, retried, dup, preStart, tools, cancels, batch, bg, bgDraining>>
    /\ act' = [name |-> "Handoff", m |-> None]

Next ==
    \/ \E m \in Msgs : Send(m) \/ Retry(m)
    \/ Start \/ ModelText \/ ToolArgs \/ ToolCall \/ ToolNext \/ ToolEnd \/ ToolYield
    \/ \E j \in DOMAIN bg : BgStart(j) \/ BgEnd(j) \/ ModelStop(j)
    \/ Cancel \/ Handoff

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties *)

\* The turns whose context holds m, and how many copies of m each holds.
Holders(m) == {i \in DOMAIN turns : turns[i].state # "waiting" /\ m \in turns[i].ctx}
Times(m) == Cardinality(Holders(m)) * (IF m \in dup THEN 2 ELSE 1)

\* No message reaches the model twice.
AtMostOnce == \A m \in Msgs : Times(m) <= 1

\* With nothing running or waiting, every message sent is in exactly one
\* turn.
Quiescent == ~Running /\ WaitingAt = {}
NothingLost == Quiescent => \A i \in DOMAIN sent : Times(sent[i]) = 1

\* Turns start in the order their owners were sent.
SentIndex(m) == CHOOSE i \in DOMAIN sent : sent[i] = m
InOrder == \A i, j \in DOMAIN turns : i < j => SentIndex(turns[i].owner) < SentIndex(turns[j].owner)

\* A reply never streams while a steer waits on it.
NoSteerWaitsOnReply == phase = "gen" => queue = <<>>

\* A steer sent while a turn waited to start joins it.
PreStartJoins == \A s \in preStart : \A i \in DOMAIN turns : turns[i].owner # s

\* No remaining call in a yielded batch is skipped.
NoCallSkipped == \A j \in DOMAIN bg : bg[j].status # "skipped"

\* A background call runs or finishes only after every earlier wave in the same
\* batch has finished or stopped.
WaveOrderRespected ==
    \A j \in DOMAIN bg :
        bg[j].status \in {"running", "done"} => BarrierCleared(bg, j)

\* A cancelled turn leaves none of its background calls waiting or running.
NoStrandedOnCancel ==
    \A i \in DOMAIN turns :
        turns[i].state = "cancelled" =>
            \A j \in DOMAIN bg :
                bg[j].turn = i => bg[j].status \notin {"waiting", "running"}

=============================================================================
