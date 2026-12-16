------------------------------ MODULE AskWait ------------------------------
(***************************************************************************)
(* `fx tool ask`, sent by a bash program through the tool bridge, together *)
(* with an MCP elicitation (`fx mcp call`) in the same program. This is    *)
(* the design for slice 8, built in src/core/tool_bridge/bridge.zig (the   *)
(* prompt lock), src/core/tooling/tool_runtime.zig (runBridgeAsk and       *)
(* QuestionWatch), src/core/app/app_agent_runtime.zig (DeadlineWatch), and *)
(* src/core/agent/worker_runtime.zig (the serialized question slot and     *)
(* per-request tickets). tests/tla/drivers/tool_bridge/ walks every        *)
(* distinct step on the real code, checks recorded traces against          *)
(* TraceAskWait.tla, and catches all planted bugs in ask-mutations.json.   *)
(*                                                                         *)
(* A question opens in the session's one question slot                     *)
(* (`worker_runtime.zig` `requestQuestionBatchAnswerBlockingWithTicket`),  *)
(* which serializes callers with `worker_cond`: a request that finds the   *)
(* slot taken waits on its ticket until the slot frees or its ticket is    *)
(* cancelled. `fx tool ask` still holds `bridge.prompt` (`lock`) across    *)
(* the request so permission prompts and ask prompts stay one at a time,   *)
(* while an MCP elicitation enters the slot without holding `bridge.prompt`*)
(* (`ElicitReqs`).                                                         *)
(*                                                                         *)
(* Each request carries its own ticket: QuestionWatch and DeadlineWatch    *)
(* call `cancelQuestionTicket(ticket)` so cancelling or timing out one     *)
(* request never ends another request's shown question. A turn cancel      *)
(* (`Esc`, `requestInteractiveCancel`, `requestTurnCancel`) sets           *)
(* `cancelled`, ends the shown question and every waiting request of that  *)
(* turn (`cancelQuestionWaitersLocked`), and stops any request of that     *)
(* cancelled turn from entering the slot; the next turn (`Run`) clears     *)
(* `cancelled`.                                                            *)
(*                                                                         *)
(* A bash call may yield while a question is open. The call returns, and   *)
(* the program runs on: the bridge keeps serving the program until its     *)
(* command ends, and the question stays open until the person answers it,  *)
(* the turn is cancelled, or its program ends. A yield never ends it. A    *)
(* request sent while the program runs is served, before or after a yield; *)
(* one sent after the program ended is refused.                            *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    AskReqs,      \* `fx tool ask` clients that hold `bridge.prompt`, such as {1, 2}
    ElicitReqs,   \* MCP elicitation clients without `bridge.prompt`, such as {3}
    MaxPrograms,  \* how many programs the model may run
    Mutation      \* "none", or one planted defect that check.sh names

Reqs == AskReqs \cup ElicitReqs

VARIABLES
    prog,      \* the last program: "none", "running", or "gone"
    programs,  \* programs started so far
    ui,        \* the host can show a question (the TUI); FALSE for fx ask and ACP
    bash,      \* the model's bash call: "idle", "first", or "yielded"
    cancelled, \* the current turn was cancelled (Esc, requestInteractiveCancel, requestTurnCancel)
    req,       \* each request: "none", "queued", "slot_wait", "shown", or "done"
    lock,      \* the bridge's prompt lock: 0, or the AskReq that holds it
    slot,      \* the session's question slot: 0, or the request it shows
    crashed,   \* a question was put into a full slot without waiting, so assert fired
    asked,     \* questions that the last program showed
    told       \* what each request told its client

vars == <<prog, programs, ui, bash, cancelled, req, lock, slot, crashed, asked, told>>

NoReq == 0

Init ==
    /\ prog = "none"
    /\ programs = 0
    /\ ui \in BOOLEAN
    /\ bash = "idle"
    /\ cancelled = FALSE
    /\ req = [r \in Reqs |-> "none"]
    /\ lock = NoReq
    /\ slot = NoReq
    /\ crashed = FALSE
    /\ asked = 0
    /\ told = [r \in Reqs |-> "none"]

Inside == bash \in {"first", "yielded"}

Open(r) == req[r] \in {"queued", "slot_wait", "shown"}

NoneOpen == \A r \in Reqs : ~Open(r)

InSlot(r) == req[r] \in {"slot_wait", "shown"}

WaitersAfter(removed) == {w \in Reqs : w # removed /\ req[w] = "slot_wait"}

NextWaiter(removed) ==
    CHOOSE w \in WaitersAfter(removed) : \A u \in WaitersAfter(removed) : w <= u

\* Ends request r with what it tells its client. If r held the slot and another
\* request is waiting on `worker_cond`, that waiter enters the slot at once.
End(r, what) ==
    /\ told' = [told EXCEPT ![r] = what]
    /\ lock' = IF lock = r THEN NoReq ELSE lock
    /\ IF slot = r /\ WaitersAfter(r) # {}
       THEN LET w == NextWaiter(r)
            IN /\ req' = [req EXCEPT ![r] = "done", ![w] = "shown"]
               /\ slot' = w
               /\ asked' = asked + 1
       ELSE /\ req' = [req EXCEPT ![r] = "done"]
            /\ slot' = IF slot = r THEN NoReq ELSE slot
            /\ UNCHANGED asked

\* Ends the shown question and every request waiting in the slot when the turn cancels.
CancelAllInSlot(what) ==
    LET ended == {x \in Reqs : InSlot(x)}
    IN /\ req' = [x \in Reqs |-> IF x \in ended THEN "done" ELSE req[x]]
       /\ told' = [x \in Reqs |-> IF x \in ended THEN what ELSE told[x]]
       /\ lock' = IF lock \in ended THEN NoReq ELSE lock
       /\ slot' = NoReq
       /\ UNCHANGED asked

\* Under Mutation = "withdraw-any", a timeout of waiter r cancels whoever holds
\* `slot` instead, freeing the slot so r enters it.
StealCancel(q, r) ==
    /\ told' = [told EXCEPT ![q] = "withdrawn"]
    /\ lock' = IF lock = q THEN NoReq ELSE lock
    /\ req' = [req EXCEPT ![q] = "done", ![r] = "shown"]
    /\ slot' = r
    /\ asked' = asked + 1

\* The model calls bash with a new program on a fresh uncancelled turn.
Run ==
    /\ bash = "idle"
    /\ prog # "running"
    /\ programs < MaxPrograms
    /\ prog' = "running"
    /\ programs' = programs + 1
    /\ bash' = "first"
    /\ cancelled' = FALSE
    /\ req' = [r \in Reqs |-> "none"]
    /\ told' = [r \in Reqs |-> "none"]
    /\ asked' = 0
    /\ UNCHANGED <<ui, lock, slot, crashed>>

\* The yield time passes. The call returns, and the program runs on. Open
\* requests are left as they are: the bridge keeps serving them.
Yield ==
    /\ bash = "first"
    /\ prog = "running"
    /\ bash' = "yielded"
    /\ UNCHANGED <<prog, programs, ui, cancelled, req, lock, slot, crashed, asked, told>>

\* The program ended, and the bridge's requests have ended, so the call returns.
Return ==
    /\ Inside
    /\ prog = "gone"
    /\ NoneOpen
    /\ bash' = "idle"
    /\ UNCHANGED <<prog, programs, ui, cancelled, req, lock, slot, crashed, asked, told>>

\* The program exits, or it is killed, and its sockets close. The question on
\* screen and every request waiting in the slot are withdrawn in the same step:
\* a question whose program ends is withdrawn at once, and no answer follows it.
Gone ==
    /\ prog = "running"
    /\ prog' = "gone"
    /\ IF Mutation = "watch-off"
       THEN UNCHANGED <<req, lock, slot, asked, told>>
       ELSE CancelAllInSlot("withdrawn")
    /\ UNCHANGED <<programs, ui, bash, cancelled, crashed>>

LockFree == lock = NoReq \/ Mutation = "admission-lock-only"

\* Request r enters the worker's question slot. If the slot is taken, it waits
\* on `worker_cond` (`"slot_wait"`), unless `slot-no-wait` asserts and crashes.
EnterSlot(r) ==
    IF slot = NoReq
    THEN /\ slot' = r
         /\ req' = [req EXCEPT ![r] = "shown"]
         /\ asked' = asked + 1
         /\ crashed' = crashed
    ELSE IF Mutation = "slot-no-wait"
         THEN /\ slot' = slot
              /\ req' = [req EXCEPT ![r] = "shown"]
              /\ asked' = asked + 1
              /\ crashed' = TRUE
         ELSE /\ slot' = slot
              /\ req' = [req EXCEPT ![r] = "slot_wait"]
              /\ UNCHANGED <<asked, crashed>>

\* Client r sends `fx tool ask` (AskReqs, takes bridge.prompt) or `fx mcp call`
\* elicitation (ElicitReqs, enters slot directly without bridge.prompt).
\* A request sent while the program runs is served, before or after its bash call
\* yields. A request sent when no program has run, or after the program ended, is
\* refused: no registration is live then.
Send(r) ==
    /\ req[r] = "none"
    /\ \/ /\ prog \in {"none", "gone"}
          /\ End(r, "unavailable")
          /\ UNCHANGED crashed
       \/ /\ prog = "running"
          /\ ~cancelled
          /\ \/ /\ ~ui
                /\ End(r, "no-ui")
                /\ UNCHANGED crashed
             \/ /\ ui /\ r \in AskReqs /\ LockFree
                /\ lock' = IF Mutation = "admission-lock-only" THEN lock ELSE r
                /\ EnterSlot(r)
                /\ UNCHANGED told
             \/ /\ ui /\ r \in AskReqs /\ ~LockFree
                /\ req' = [req EXCEPT ![r] = "queued"]
                /\ UNCHANGED <<told, lock, slot, crashed, asked>>
             \/ /\ ui /\ r \in ElicitReqs
                /\ EnterSlot(r)
                /\ UNCHANGED <<lock, told>>
    /\ UNCHANGED <<prog, programs, ui, bash, cancelled>>

\* A queued AskReq whose program is gone gives up without entering the slot.
GiveUp(r) ==
    /\ r \in AskReqs
    /\ req[r] = "queued"
    /\ prog = "gone"
    /\ lock = NoReq
    /\ End(r, "gave-up")
    /\ UNCHANGED <<prog, programs, ui, bash, cancelled, crashed>>

\* The queued AskReqs, in order: the first of them takes `bridge.prompt` when it is free.
QueuedAsk == {q \in AskReqs : req[q] = "queued"}
NextQueued == CHOOSE q \in QueuedAsk : \A u \in QueuedAsk : q <= u

\* The answer ends r, which holds the prompt lock and the slot. The lock passes to the
\* first queued AskReq in the same step, which shows its question at once, or waits
\* in the slot when a waiter took the slot (`Show` is part of this step).
AnswerHandOff(r) ==
    LET q == NextQueued
    IN /\ told' = [told EXCEPT ![r] = "answer"]
       /\ lock' = q
       /\ IF WaitersAfter(r) # {}
          THEN LET w == NextWaiter(r)
               IN /\ req' = [req EXCEPT ![r] = "done", ![w] = "shown", ![q] = "slot_wait"]
                  /\ slot' = w
                  /\ asked' = asked + 1
                  /\ crashed' = crashed
          ELSE /\ req' = [req EXCEPT ![r] = "done", ![q] = "shown"]
               /\ slot' = q
               /\ asked' = asked + 1
               /\ crashed' = crashed

\* The person answers the question on screen, while its program runs.
Answer(r) ==
    /\ req[r] = "shown"
    /\ prog = "running"
    /\ IF lock = r /\ QueuedAsk # {}
       THEN AnswerHandOff(r)
       ELSE /\ End(r, "answer")
            /\ UNCHANGED <<crashed>>
    /\ UNCHANGED <<prog, programs, ui, bash, cancelled>>

\* The person presses Esc on the question on screen. That cancels the turn,
\* ending r and any waiting request in the slot (unless cancel-shown-only).
Esc(r) ==
    /\ req[r] = "shown"
    /\ cancelled' = TRUE
    /\ prog' = IF prog = "running" THEN "gone" ELSE prog
    /\ IF Mutation = "cancel-shown-only"
       THEN End(r, "esc")
       ELSE CancelAllInSlot("esc")
    /\ UNCHANGED <<programs, ui, bash, crashed>>

\* `requestTurnCancel` or `requestInteractiveCancel` cancels the running turn:
\* ends the shown question and every waiting request in the slot.
TurnCancel ==
    /\ prog = "running"
    /\ ~cancelled
    /\ cancelled' = TRUE
    /\ prog' = "gone"
    /\ IF Mutation = "cancel-shown-only"
       THEN IF slot # NoReq
            THEN End(slot, "cancelled")
            ELSE UNCHANGED <<req, lock, slot, asked, told>>
       ELSE CancelAllInSlot("cancelled")
    /\ UNCHANGED <<programs, ui, bash, crashed>>

\* DeadlineWatch times out an MCP elicitation while the program runs.
Timeout(r) ==
    /\ r \in ElicitReqs
    /\ req[r] \in {"shown", "slot_wait"}
    /\ prog = "running"
    /\ IF Mutation = "withdraw-any" /\ slot # NoReq /\ slot # r
       THEN StealCancel(slot, r)
       ELSE End(r, "timed-out")
    /\ UNCHANGED <<prog, programs, ui, bash, cancelled, crashed>>

Next ==
    \/ Run \/ Yield \/ Return \/ Gone \/ TurnCancel
    \/ \E r \in Reqs : Send(r) \/ GiveUp(r) \/ Answer(r) \/ Esc(r) \/ Timeout(r)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Return)
    /\ \A r \in Reqs : WF_vars(GiveUp(r))

-----------------------------------------------------------------------------
\* Rules.

TypeOK ==
    /\ prog \in {"none", "running", "gone"}
    /\ programs \in 0..MaxPrograms
    /\ ui \in BOOLEAN
    /\ bash \in {"idle", "first", "yielded"}
    /\ cancelled \in BOOLEAN
    /\ req \in [Reqs -> {"none", "queued", "slot_wait", "shown", "done"}]
    /\ lock \in AskReqs \cup {NoReq}
    /\ slot \in Reqs \cup {NoReq}
    /\ crashed \in BOOLEAN
    /\ asked \in 0..Cardinality(Reqs)
    /\ told \in [Reqs -> {"none", "answer", "esc", "cancelled", "withdrawn", "timed-out", "gave-up", "no-ui", "unavailable"}]

\* A question never goes into a full slot without waiting, so the assert never fires.
NoCrash == ~crashed

\* One question at most is on screen.
OneShown == Cardinality({r \in Reqs : req[r] = "shown"}) <= 1

\* The slot belongs to a question on screen, or to no one.
SlotIsShown == slot # NoReq => req[slot] = "shown"

\* `bridge.prompt` is held only by an AskReq that is waiting on or holding the slot.
LockIsAsk == lock # NoReq => (lock \in AskReqs /\ InSlot(lock))

\* Two `fx tool ask` requests never enter the worker slot at once (`bridge.prompt` serializes them).
AtMostOneAskInSlot == Cardinality({r \in AskReqs : InSlot(r)}) <= 1

\* A request is open only while its bash call runs, first or yielded.
OpenOnlyInCall == \A r \in Reqs : Open(r) => Inside

\* No question opens on a host without a question UI.
NoQuestionWithoutUi == ~ui => \A r \in Reqs : req[r] # "shown"

\* A withdraw or timeout never cancels another request's question while the program runs.
NoForeignCancel == \A r \in Reqs : (told[r] \in {"withdrawn", "esc", "cancelled"} => prog = "gone")

\* No request of a cancelled turn stays waiting in or becomes shown in the slot.
NoQuestionOnCancelledTurn == cancelled => \A r \in Reqs : ~InSlot(r)

\* Once a turn is cancelled, no new question opens until the next turn (`Run`).
NoShowAfterCancel == [][(cancelled /\ cancelled') => (asked' = asked /\ \A r \in Reqs : req'[r] # "shown")]_vars

\* A queued AskReq is shown or waits in the slot only when no earlier queued AskReq waits.
FifoShow ==
    [][\A q \in AskReqs : (req[q] = "queued" /\ req'[q] \in {"shown", "slot_wait"})
        => \A u \in AskReqs : (req[u] = "queued" => u >= q)]_vars

\* A request that has ended stays ended within its program: nothing shows it, or answers it, later.
\* (`Run` starts a new program, and clears every request.)
DoneStays == [][(prog' = prog) => \A r \in Reqs : req[r] = "done" => req'[r] = "done"]_vars

\* A queued AskReq waits only while another request holds `bridge.prompt`.
QueueBehindLock == (prog = "running" /\ QueuedAsk # {}) => lock # NoReq

\* A yield changes no request: a question open at the yield stays open, and its
\* answer or cancel still reaches its program.
YieldKeepsQuestion ==
    [][(bash = "first" /\ bash' = "yielded") => (req' = req /\ told' = told /\ lock' = lock /\ slot' = slot)]_vars

\* A question leaves the slot only by an answer, an Esc, a turn cancel, a withdraw,
\* or a timeout. Nothing else ends it, not even its program's end.
EndsOnlyByItsEnd ==
    [][\A r \in Reqs : (req[r] \in {"shown", "slot_wait"} /\ req'[r] = "done")
        => told'[r] \in {"answer", "esc", "cancelled", "withdrawn", "timed-out"}]_vars

\* An answer or a cancel of one program's question never reaches a later program:
\* a new call starts with no request open and nothing in the slot or on the lock.
NoAnswerCarriesOver ==
    [][(bash = "idle" /\ bash' = "first") => (slot = NoReq /\ lock = NoReq)]_vars

\* A question whose program is gone ends, even when no one answers it.
QuestionEndsWhenGone ==
    \A r \in Reqs : [](req[r] \in {"shown", "slot_wait"} /\ prog = "gone" => <>(~InSlot(r)))

\* A bash call whose program is gone returns.
CallReturnsWhenGone == [](Inside /\ prog = "gone" => <>(bash = "idle"))

-----------------------------------------------------------------------------
\* Witnesses: each must be violated, to show that TLC reaches that case.

NeverAnswered == \A r \in Reqs : told[r] # "answer"
NeverWithdrawn == \A r \in Reqs : told[r] # "withdrawn"
NeverGaveUp == \A r \in Reqs : told[r] # "gave-up"
NeverEsc == \A r \in Reqs : told[r] # "esc"
NeverEscWithWaiter == Cardinality({r \in Reqs : told[r] = "esc"}) < 2
NeverNoUi == \A r \in Reqs : told[r] # "no-ui"
NeverUnavailable == \A r \in Reqs : told[r] # "unavailable"
NeverTimedOut == \A r \in Reqs : told[r] # "timed-out"
\* A second question from one program opened after the first one ended.
NeverTwoAsked == asked < 2
\* An ask and an MCP elicitation overlapped in the worker's slot.
NeverSlotWaited == \A r \in Reqs : req[r] # "slot_wait"
\* A question was answered after its call yielded, so the answer reached a running program.
NeverAnsweredAfterYield == \A r \in Reqs : ~(told[r] = "answer" /\ bash = "yielded")

=============================================================================
