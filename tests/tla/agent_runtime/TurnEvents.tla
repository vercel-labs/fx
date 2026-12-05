----------------------------- MODULE TurnEvents -----------------------------
(***************************************************************************)
(* What the agent loop tells one front end about a turn, through           *)
(* AgentRuntimeDeps.emit (src/libfx/agent/runtime/turn_event.zig and        *)
(* deps.zig), and what the front end's client sees.                        *)
(*                                                                         *)
(* The loop emits its events one at a time, in its own order. Each event's *)
(* payload is memory the loop allocated. emit lends the event: the front   *)
(* end handles it during the call and copies what it keeps, and the loop   *)
(* frees the payload once emit returns.                                    *)
(*                                                                         *)
(*  - A front end that writes at once, as fx acp, fx ask, and libfx (the   *)
(*    Node addon and fx-core.wasm) do, shows the event during the call.    *)
(*  - The TUI (Queued) copies the event into its queue during the call.   *)
(*    Its screen thread shows the copy later, in queue order, and frees   *)
(*    it.                                                                  *)
(*                                                                         *)
(* A turn starts with a start event and ends with one end event. A tool   *)
(* call is a tool_start and a tool_end with the same call number, and a   *)
(* permission ask holds the loop until the client answers it or cancels   *)
(* the turn. With Clients, the client may also send a second prompt, a    *)
(* steer, and a cancel while the turn runs. A cancel ends the turn: the   *)
(* loop closes the call it has open and emits the end. In libfx mode       *)
(* (Libfx), the end of a cancelled turn hands the steers still queued back *)
(* to the host.                                                            *)
(*                                                                         *)
(* Today = TRUE is the rule before emit: push_event and push_diff_block   *)
(* took the loop's own payload for those kinds (Owning) and freed it, and  *)
(* the loop didn't.                                                        *)
(* turn-events-today.cfg shows LoopFrees failing.                          *)
(*                                                                         *)
(* Mutation plants one defect, and the rule each turn-events-mutation-*   *)
(* config names must catch it:                                             *)
(*   keep-lent         the TUI queues the lent payload, not a copy         *)
(*   free-in-front     a front end frees a lent payload, as push_event did *)
(*   no-free           the loop never frees what it emitted               *)
(*   drop-kind         a front end drops notices (a catch-all arm)         *)
(*   bypass-queue      the TUI shows text at once, ahead of its queue      *)
(*   second-turn       a second prompt starts a turn while one runs        *)
(*   double-end        the loop emits the end twice                        *)
(*   answer-twice      a cancel resolves the ask, and its answer counts too *)
(*   result-first      the first call's result comes before the call       *)
(*   late-event        text comes after the end                            *)
(*   cancel-as-done    the end of a cancelled turn says it is done         *)
(*   drop-steers       a cancelled libfx turn drops its queued steers      *)
(*   cancel-late       the loop runs the rest of the turn after a cancel   *)
(*   cancel-hang       the loop emits nothing after a cancel, not the end  *)
(*   no-end            the loop never emits the end                        *)
(*   result-twice      the loop emits each tool_end twice                  *)
(* Each of the last eleven has a turn-events-mutation-<name>-others config *)
(* too, which checks that every other rule still holds.                    *)
(*                                                                         *)
(* LiveSpec adds the loop's fairness: an enabled emit, return, and drain   *)
(* happen, and a client answers an open ask. CancelledTurnEnds needs it.   *)
(*                                                                         *)
(* Script is what the loop emits when nothing cancels the turn. A run of  *)
(* the real fx through tests/tla/drivers/agent_runtime/turn_events.ts     *)
(* sets it from the fake Gateway's replies, and TurnEventsTrace.tla checks *)
(* that run.                                                               *)
(***************************************************************************)
EXTENDS Naturals, Sequences, TurnRules

CONSTANTS
    Script,     \* the events the loop emits, in order: records [k, c]
    Queued,     \* TRUE: the TUI; FALSE: fx acp, fx ask, or libfx
    Libfx,      \* TRUE: libfx, whose cancelled turn hands steers back
    Clients,    \* TRUE: the client may prompt, steer, and cancel
    MaxSteers,  \* the steers a client sends at most
    Today,      \* the ownership rule before emit
    Mutation    \* "none" or one planted defect

Kinds == {"start", "text", "tool", "tool_start", "tool_end", "ask",
          "diff", "notice", "worker", "end"}
Owning == {"worker", "diff"}    \* the kinds push_event and push_diff_block take
Max == Len(Script)
Cap == Max + 3                  \* room for a cancel's events and one extra
Mem == {"none", "live", "freed"}
None == [k |-> "none", c |-> 0]
Calls == {Script[j].c : j \in 1..Max} \cup {0}
AskIds == {Script[j].c : j \in {i \in 1..Max : Script[i].k = "ask"}}
Event == [k : Kinds, c : Calls]

ASSUME /\ Max >= 2
       /\ \A j \in 1..Max : Script[j] \in Event
       /\ Script[1].k = "start" /\ Script[Max].k = "end"

VARIABLES
    n,          \* events the loop emitted
    ev,         \* [1..Cap -> Event or None]: what each emitted event was
    pos,        \* the next event of Script the loop emits
    extra,      \* an event the loop emits before anything else, or None
    inEmit,     \* the event in an emit call, 0 between calls
    buf,        \* [1..Cap -> Mem]: each event's payload, the loop's memory
    freedBy,    \* [1..Cap -> {"none", "loop", "front"}]
    copy,       \* [1..Cap -> Mem]: the front end's or the shim's copy
    aliased,    \* [1..Cap -> BOOLEAN]: the queue holds the loop's payload itself
    queue,      \* the TUI's queue, as event numbers
    shown,      \* the events the front end showed, in order
    bad,        \* memory was read after it was freed, or freed twice
    open,       \* the loop emitted the start and not yet the end
    ended,      \* the loop emitted the end
    reason,     \* why the turn ended: "none", "done", or "cancelled"
    cancel,     \* the client cancelled the turn
    cancelAt,   \* when: "none", "open" (while the turn ran), or "after"
    prompted,   \* the client sent a second prompt
    steers,     \* the steers the client sent
    handedBack, \* the steers the end handed back to the host
    waiting,    \* the permission ask the loop waits on, 0 for none
    resolved,   \* [AskIds -> Nat]: how often each ask was answered or cancelled
    openCall,   \* the tool call the loop has open, 0 for none
    cutCall,    \* the tool call the loop had open when the client cancelled
    stray       \* after a cancel, the loop emitted more than the end and that call's end

vars == <<n, ev, pos, extra, inEmit, buf, freedBy, copy, aliased, queue,
          shown, bad, open, ended, reason, cancel, cancelAt, prompted,
          steers, handedBack, waiting, resolved, openCall, cutCall, stray>>

\* What the client got, in order.
Sent == [j \in 1..Len(shown) |-> ev[shown[j]]]

Init ==
    /\ n = 0 /\ inEmit = 0 /\ pos = 1 /\ extra = None
    /\ ev = [i \in 1..Cap |-> None]
    /\ buf = [i \in 1..Cap |-> "none"]
    /\ freedBy = [i \in 1..Cap |-> "none"]
    /\ copy = [i \in 1..Cap |-> "none"]
    /\ aliased = [i \in 1..Cap |-> FALSE]
    /\ queue = <<>> /\ shown = <<>> /\ bad = FALSE
    /\ open = FALSE /\ ended = FALSE /\ reason = "none"
    /\ cancel = FALSE /\ cancelAt = "none" /\ prompted = FALSE
    /\ steers = 0 /\ handedBack = 0
    /\ waiting = 0 /\ resolved = [a \in AskIds |-> 0] /\ openCall = 0
    /\ cutCall = 0 /\ stray = FALSE

\* The first tool call in Script, for result-first.
FirstStart == CHOOSE j \in 1..Max :
                  Script[j].k = "tool_start"
                  /\ \A h \in 1..j - 1 : Script[h].k # "tool_start"
FirstEnd == CHOOSE j \in 1..Max :
                Script[j].k = "tool_end" /\ Script[j].c = Script[FirstStart].c

Planned(p) ==
    IF Mutation = "result-first" /\ p = FirstStart THEN Script[FirstEnd]
    ELSE IF Mutation = "result-first" /\ p = FirstEnd THEN Script[FirstStart]
    ELSE Script[p]

\* After a cancel, the loop ends the call it has open and then the turn.
\* cancel-late plants that it runs on to the end of Script instead, and
\* cancel-hang that it emits nothing more.
Stopping == cancel /\ ~ended /\ Mutation \notin {"cancel-late", "cancel-hang"}

\* no-end plants a loop that never emits the end.
Unended(e) == IF Mutation = "no-end" /\ e.k = "end" THEN None ELSE e

NextEvent ==
    IF extra # None THEN extra
    ELSE IF ended THEN None
    ELSE IF cancel /\ Mutation = "cancel-hang" THEN None
    ELSE IF Stopping
         THEN Unended(IF openCall # 0 THEN [k |-> "tool_end", c |-> openCall]
                      ELSE [k |-> "end", c |-> 0])
    ELSE IF pos <= Max THEN Unended(Planned(pos))
    ELSE None

\* The front end gets the loop's own payload, which it then owns: before
\* emit, for the owning kinds.
HandedOver(k) == Today /\ k \in Owning
Dropped(k) == Mutation = "drop-kind" /\ k = "notice"
\* The TUI keeps the loop's payload itself, not a copy.
Kept(k) == HandedOver(k) \/ Mutation = "keep-lent"

\* The loop emits its next event. The front end handles it during the call.
\* The loop does not go on while a permission ask waits for its answer.
Emit ==
    /\ inEmit = 0 /\ waiting = 0 /\ n < Cap
    /\ NextEvent # None
    /\ LET i == n + 1
           e == NextEvent
           k == e.k
           first == e.k = "end" /\ ~ended
       IN
       /\ n' = i /\ inEmit' = i
       /\ ev' = [ev EXCEPT ![i] = e]
       /\ pos' = IF extra = None /\ ~Stopping THEN pos + 1 ELSE pos
       /\ extra' = IF extra # None THEN None
                   ELSE IF first /\ Mutation = "late-event" THEN [k |-> "text", c |-> 0]
                   ELSE IF first /\ Mutation = "double-end" THEN e
                   ELSE IF k = "tool_end" /\ Mutation = "result-twice" THEN e
                   ELSE None
       /\ open' = IF k = "start" THEN TRUE ELSE IF first THEN FALSE ELSE open
       /\ ended' = (ended \/ first)
       /\ reason' = IF first THEN (IF cancel /\ Mutation # "cancel-as-done" THEN "cancelled" ELSE "done")
                     ELSE reason
       /\ handedBack' = IF first /\ cancel /\ Libfx /\ Mutation # "drop-steers"
                        THEN steers ELSE handedBack
       \* An extra event is another rule's planted defect, so it is left to that rule.
       /\ stray' = (stray \/ (cancel /\ ~ended /\ extra = None
                              /\ ~(k = "end" \/ (k = "tool_end" /\ e.c = cutCall))))
       /\ waiting' = IF k = "ask" THEN e.c ELSE waiting
       /\ openCall' = IF k = "tool_start" THEN e.c
                      ELSE IF k = "tool_end" /\ e.c = openCall THEN 0
                      ELSE openCall
       /\ IF Queued /\ ~Dropped(k) /\ ~(Mutation = "bypass-queue" /\ k = "text")
          THEN \* The TUI queues a copy, or the payload it keeps.
               /\ queue' = Append(queue, i)
               /\ aliased' = [aliased EXCEPT ![i] = Kept(k)]
               /\ copy' = [copy EXCEPT ![i] = IF Kept(k) THEN "none" ELSE "live"]
               /\ shown' = shown
               /\ buf' = [buf EXCEPT ![i] = "live"]
               /\ freedBy' = freedBy
          ELSE \* Shown at once, or dropped. A front end frees what it owns:
               \* a handed-over payload or, by mistake, the lent payload.
               /\ queue' = queue /\ aliased' = aliased
               /\ shown' = IF Dropped(k) THEN shown ELSE Append(shown, i)
               /\ copy' = copy
               /\ IF HandedOver(k) \/ (Mutation = "free-in-front" /\ k \in Owning)
                  THEN /\ buf' = [buf EXCEPT ![i] = "freed"]
                       /\ freedBy' = [freedBy EXCEPT ![i] = "front"]
                  ELSE /\ buf' = [buf EXCEPT ![i] = "live"]
                       /\ freedBy' = freedBy
       /\ UNCHANGED <<bad, cancel, cancelAt, prompted, steers, resolved, cutCall>>

\* emit returns, and the loop frees the payload, unless it handed it over
\* under the old rule.
Return ==
    /\ inEmit # 0
    /\ LET i == inEmit IN
       /\ inEmit' = 0
       /\ IF HandedOver(ev[i].k) \/ Mutation = "no-free"
          THEN UNCHANGED <<buf, freedBy, bad>>
          ELSE IF buf[i] = "freed"
               THEN /\ bad' = TRUE
                    /\ UNCHANGED <<buf, freedBy>>
               ELSE /\ buf' = [buf EXCEPT ![i] = "freed"]
                    /\ freedBy' = [freedBy EXCEPT ![i] = "loop"]
                    /\ UNCHANGED bad
    /\ UNCHANGED <<n, ev, pos, extra, copy, aliased, queue, shown, open,
                   ended, reason, cancel, cancelAt, prompted, steers,
                   handedBack, waiting, resolved, openCall, cutCall, stray>>

\* The TUI's screen thread shows the head of its queue and frees what it
\* held, at any time, also while the loop is in an emit call.
Drain ==
    /\ queue # <<>>
    /\ LET i == Head(queue)
           held == IF aliased[i] THEN buf[i] ELSE copy[i]
       IN
       /\ queue' = Tail(queue)
       /\ shown' = Append(shown, i)
       /\ IF held = "freed"
          THEN /\ bad' = TRUE
               /\ UNCHANGED <<buf, freedBy, copy>>
          ELSE IF aliased[i]
               THEN /\ buf' = [buf EXCEPT ![i] = "freed"]
                    /\ freedBy' = [freedBy EXCEPT ![i] = "front"]
                    /\ UNCHANGED <<copy, bad>>
               ELSE /\ copy' = [copy EXCEPT ![i] = "freed"]
                    /\ UNCHANGED <<buf, freedBy, bad>>
    /\ UNCHANGED <<n, ev, pos, extra, inEmit, aliased, open, ended, reason,
                   cancel, cancelAt, prompted, steers, handedBack, waiting,
                   resolved, openCall, cutCall, stray>>

LoopVars == <<n, ev, pos, inEmit, buf, freedBy, copy, aliased, queue, shown,
              bad, open, ended, reason, handedBack, openCall, stray>>

\* The client answers the ask the loop waits on.
Answer ==
    /\ waiting # 0
    /\ resolved' = [resolved EXCEPT ![waiting] = @ + 1]
    /\ waiting' = 0
    /\ UNCHANGED <<cancel, cancelAt, prompted, steers, extra, cutCall>>
    /\ UNCHANGED LoopVars

\* The client cancels the turn, while it runs or after it ended. A cancel
\* resolves the ask the loop waits on; answer-twice plants that the ask
\* still waits for its answer.
Cancel ==
    /\ Clients /\ ~cancel /\ (open \/ ended)
    /\ cancel' = TRUE
    /\ cancelAt' = IF ended THEN "after" ELSE "open"
    /\ cutCall' = openCall
    /\ IF waiting # 0
       THEN /\ resolved' = [resolved EXCEPT ![waiting] = @ + 1]
            /\ waiting' = IF Mutation = "answer-twice" THEN waiting ELSE 0
       ELSE UNCHANGED <<resolved, waiting>>
    /\ UNCHANGED <<prompted, steers, extra>>
    /\ UNCHANGED LoopVars

\* The client sends a second prompt while the turn runs. fx refuses it;
\* second-turn plants that it starts a turn.
Prompt ==
    /\ Clients /\ open /\ ~prompted /\ extra = None
    /\ prompted' = TRUE
    /\ extra' = IF Mutation = "second-turn" THEN [k |-> "start", c |-> 0] ELSE None
    /\ UNCHANGED <<cancel, cancelAt, steers, waiting, resolved, cutCall>>
    /\ UNCHANGED LoopVars

\* The client steers the running turn, which queues the steer.
Steer ==
    /\ Clients /\ open /\ ~cancel /\ steers < MaxSteers
    /\ steers' = steers + 1
    /\ UNCHANGED <<cancel, cancelAt, prompted, waiting, resolved, extra, cutCall>>
    /\ UNCHANGED LoopVars

Next == Emit \/ Return \/ Drain \/ Answer \/ Cancel \/ Prompt \/ Steer

Spec == Init /\ [][Next]_vars

\* The loop's fairness: an enabled emit, return, or drain happens, and a client
\* answers an ask the loop waits on.
LiveSpec == Spec /\ WF_vars(Emit) /\ WF_vars(Return) /\ WF_vars(Drain) /\ WF_vars(Answer)

Done == ended /\ inEmit = 0 /\ queue = <<>> /\ extra = None

-----------------------------------------------------------------------------
TypeOK ==
    /\ n \in 0..Cap /\ inEmit \in 0..Cap /\ pos \in 1..Max + 1
    /\ ev \in [1..Cap -> Event \cup {None}]
    /\ extra \in Event \cup {None}
    /\ buf \in [1..Cap -> Mem] /\ copy \in [1..Cap -> Mem]
    /\ freedBy \in [1..Cap -> {"none", "loop", "front"}]
    /\ aliased \in [1..Cap -> BOOLEAN]
    /\ \A j \in 1..Len(queue) : queue[j] \in 1..Cap
    /\ \A j \in 1..Len(shown) : shown[j] \in 1..Cap
    /\ bad \in BOOLEAN /\ open \in BOOLEAN /\ ended \in BOOLEAN
    /\ reason \in {"none", "done", "cancelled"}
    /\ cancel \in BOOLEAN /\ cancelAt \in {"none", "open", "after"}
    /\ prompted \in BOOLEAN
    /\ steers \in 0..MaxSteers /\ handedBack \in 0..MaxSteers
    /\ waiting \in AskIds \cup {0}
    /\ resolved \in [AskIds -> 0..2]
    /\ openCall \in Calls /\ cutCall \in Calls
    /\ stray \in BOOLEAN

\* Nothing is read after it was freed, and nothing is freed twice.
MemorySafe == ~bad

\* The front end shows the events in the order the loop emitted them.
InOrder == \A a, b \in 1..Len(shown) : a < b => shown[a] < shown[b]

\* Once the turn is over, the front end showed every event the loop emitted.
Complete == Done => shown = [j \in 1..n |-> j]

\* Once the turn is over, every payload and every copy was freed.
NoLeak == Done => \A j \in 1..n : buf[j] = "freed" /\ copy[j] \in {"none", "freed"}

\* One rule for every kind: the loop frees what it emitted, never the front
\* end.
LoopFrees == \A j \in 1..n : buf[j] = "freed" => freedBy[j] = "loop"

\* The rules of TurnRules.tla, over what the client got.
OneTurnAtATime == OneTurnAtATimeIn(Sent)
EndsOnce == EndsOnceIn(Sent)
ResultAfterCall == ResultAfterCallIn(Sent)
NothingAfterEnd == NothingAfterEndIn(Sent)

\* Each permission ask is answered or cancelled once, and by the end of the
\* turn every ask the loop made was.
AskResolvedOnce ==
    /\ \A a \in AskIds : resolved[a] <= 1
    /\ Done => \A j \in 1..n : ev[j].k = "ask" => resolved[ev[j].c] = 1

\* A cancel while the turn runs ends it, as cancelled.
CancelEnds == (ended /\ cancelAt = "open") => reason = "cancelled"

\* After a cancel, the loop emits nothing but the end and the end of the
\* tool call it had open.
StopsAfterCancel == ~stray

\* A turn cancelled while it runs ends, under LiveSpec's fairness.
CancelledTurnEnds == (cancelAt = "open") ~> ended

\* In libfx mode, the end of a cancelled turn hands every queued steer back
\* to the host.
CancelHandsBack == (ended /\ Libfx /\ reason = "cancelled") => handedBack = steers
=============================================================================
