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

\* Under Mutation = "withdraw-any", a cancel by waiter r cancels whoever holds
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

\* The yield time passes. An open bridge request holds the first call.
Yield ==
    /\ bash = "first"
    /\ prog = "running"
    /\ NoneOpen
    /\ bash' = "yielded"
    /\ UNCHANGED <<prog, programs, ui, cancelled, req, lock, slot, crashed, asked, told>>

\* The program ended, and the bridge's requests have ended, so the call returns.
Return ==
    /\ Inside
    /\ prog = "gone"
    /\ NoneOpen
    /\ bash' = "idle"
    /\ UNCHANGED <<prog, programs, ui, cancelled, req, lock, slot, crashed, asked, told>>

\* The program exits, or it is killed, and its sockets close.
Gone ==
    /\ prog = "running"
    /\ prog' = "gone"
    /\ UNCHANGED <<programs, ui, bash, cancelled, req, lock, slot, crashed, asked, told>>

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
Send(r) ==
    /\ prog = "running"
    /\ ~cancelled
    /\ req[r] = "none"
    /\ \/ /\ bash # "first"
          /\ End(r, "unavailable")
          /\ UNCHANGED crashed
       \/ /\ bash = "first" /\ ~ui
          /\ End(r, "no-ui")
          /\ UNCHANGED crashed
       \/ /\ bash = "first" /\ ui /\ r \in AskReqs /\ LockFree
          /\ lock' = IF Mutation = "admission-lock-only" THEN lock ELSE r
          /\ EnterSlot(r)
          /\ UNCHANGED told
       \/ /\ bash = "first" /\ ui /\ r \in AskReqs /\ ~LockFree
          /\ req' = [req EXCEPT ![r] = "queued"]
          /\ UNCHANGED <<told, lock, slot, crashed, asked>>
       \/ /\ bash = "first" /\ ui /\ r \in ElicitReqs
          /\ EnterSlot(r)
          /\ UNCHANGED <<lock, told>>
    /\ UNCHANGED <<prog, programs, ui, bash, cancelled>>

\* A queued AskReq takes `bridge.prompt` once it is free and enters the slot.
Show(r) ==
    /\ r \in AskReqs
    /\ req[r] = "queued"
    /\ prog = "running"
    /\ ~cancelled
    /\ LockFree
    /\ lock' = IF Mutation = "admission-lock-only" THEN lock ELSE r
    /\ EnterSlot(r)
    /\ UNCHANGED <<prog, programs, ui, bash, cancelled, told>>

\* A queued AskReq whose program is gone gives up without entering the slot.
GiveUp(r) ==
    /\ r \in AskReqs
    /\ req[r] = "queued"
    /\ prog = "gone"
    /\ lock = NoReq
    /\ End(r, "gave-up")
    /\ UNCHANGED <<prog, programs, ui, bash, cancelled, crashed>>

\* The person answers the question on screen.
Answer(r) ==
    /\ req[r] = "shown"
    /\ End(r, "answer")
    /\ UNCHANGED <<prog, programs, ui, bash, cancelled, crashed>>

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

\* QuestionWatch or DeadlineWatch withdraws r's ticket once its program is gone.
Withdraw(r) ==
    /\ req[r] \in {"shown", "slot_wait"}
    /\ prog = "gone"
    /\ Mutation # "watch-off"
    /\ IF Mutation = "withdraw-any" /\ slot # NoReq /\ slot # r
       THEN StealCancel(slot, r)
       ELSE End(r, "withdrawn")
    /\ UNCHANGED <<prog, programs, ui, bash, cancelled, crashed>>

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
    \/ \E r \in Reqs : Send(r) \/ Show(r) \/ GiveUp(r) \/ Answer(r) \/ Esc(r) \/ Withdraw(r) \/ Timeout(r)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Return)
    /\ \A r \in Reqs : WF_vars(Withdraw(r)) /\ WF_vars(GiveUp(r))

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

\* A request is open only inside the first bash call, which the bridge belongs to.
OpenOnlyInFirstCall == \A r \in Reqs : Open(r) => bash = "first"

\* No question opens on a host without a question UI.
NoQuestionWithoutUi == ~ui => \A r \in Reqs : req[r] # "shown"

\* A withdraw or timeout never cancels another request's question while the program runs.
NoForeignCancel == \A r \in Reqs : (told[r] \in {"withdrawn", "esc", "cancelled"} => prog = "gone")

\* No request of a cancelled turn stays waiting in or becomes shown in the slot.
NoQuestionOnCancelledTurn == cancelled => \A r \in Reqs : ~InSlot(r)

\* Once a turn is cancelled, no new question opens until the next turn (`Run`).
NoShowAfterCancel == [][(cancelled /\ cancelled') => (asked' = asked /\ \A r \in Reqs : req'[r] # "shown")]_vars

\* The bash call never yields while a request is open.
NoYieldWhileOpen == [][bash = "first" /\ bash' = "yielded" => NoneOpen]_vars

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

=============================================================================
