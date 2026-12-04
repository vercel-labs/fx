---------------------------- MODULE AcpTuiClient ----------------------------
(***************************************************************************)
(* The TUI as a client of its own session (S14c, decision 7): it reads the *)
(* same protocol messages a joining client reads, in memory.               *)
(*                                                                         *)
(* One turn emits the events in Kinds, in order. An event of a kind with a *)
(* protocol form becomes one message at its hook point, and the session's *)
(* one delivery puts that message on the TUI's in-memory queue and on a    *)
(* joining client's socket in the same step. The kinds name the hook       *)
(* points that build a turn's messages (src/protocol/libfx/turn_messages.zig):*)
(*  - "event": the loop's own event (text, notices, progress, a tool's    *)
(*    card, diffs, model calls);                                           *)
(*  - "exec": a tool call's completion, from the call's execution;         *)
(*  - "deferred": a file edit's completion, which the loop sends after the *)
(*    file's hand-off (`publish_deferred_tool_completion`);               *)
(*  - "output": a command's output and its end, from the output callback;  *)
(*  - "mcp": an MCP tool's progress;                                       *)
(*  - "web": a web search's or fetch's progress;                           *)
(*  - "compaction": a compaction's begin, run and settle hooks;            *)
(*  - "finish": the turn's end, which closes the cards left open;          *)
(*  - "report": a subagent's report update.                                *)
(* A "local" event is a local host event, such as the model picker         *)
(* opening, or the reply the response-language check holds back, which    *)
(* the TUI previews (`TextEmission.staged_source` and `staged_dropped`):   *)
(* only the TUI gets it, from its own queue.                               *)
(*                                                                         *)
(* Mode says where the TUI draws a fact from:                              *)
(*  - "none": today. The TUI draws from its own worker events and builds   *)
(*    no messages.                                                         *)
(*  - "shadow": S14c-1. The TUI still draws from its worker events, and   *)
(*    also builds the messages, which it reads and does not draw.         *)
(*  - "protocol": S14c-2. The TUI draws each fact with a protocol form    *)
(*    from its message, and a local event from its own queue.             *)
(*                                                                         *)
(* Rules:                                                                  *)
(*  - SameMessages: in shadow and protocol mode, the TUI and the joiner    *)
(*    each read a prefix of the same messages, in the turn's order, and    *)
(*    once the turn is read, the same messages. It looks at the messages   *)
(*    that carry the turn's facts; a local event is LocalStaysLocal's.     *)
(*  - LocalStaysLocal: no local event reaches the joiner's socket.         *)
(*  - DrawnOnce: the TUI draws each event at most once, and once the turn  *)
(*    is read it has drawn every event.                                    *)
(*                                                                         *)
(* Planted bugs, each breaking one rule:                                   *)
(*  - "worker-mapping": the TUI builds its messages from its worker events,*)
(*    which carry no tool call's completion, so its queue lacks the        *)
(*    "exec" messages.                                                     *)
(*  - "local-leak": a local event is delivered to every client.            *)
(*  - "draw-both": in protocol mode, the TUI also draws from its worker    *)
(*    events.                                                              *)
(*                                                                         *)
(* ReachesDeferred says whether the TUI's loop reaches the deferred       *)
(* completion point. Before S14c-2(a) it did not (X150): the TUI set no    *)
(* `publish_deferred_tool_completion` hook, so its messages lacked the     *)
(* edit's completion, and its turn's end closed that card as failed.       *)
(* AcpTuiClientToday (shadow mode, ReachesDeferred FALSE) is that TUI and *)
(* violates SameMessages on that card alone, and AcpTuiClientBefore (Mode  *)
(* "none", the TUI before S14c-1) violates it with no messages.            *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Kinds,      \* The turn's events, as a sequence of the kinds above.
    Mode,       \* "none", "shadow" or "protocol".
    Planted,    \* "none", "worker-mapping", "local-leak" or "draw-both".
    ReachesDeferred \* Whether the TUI's loop reaches the deferred completion point.

HookKinds == {"event", "exec", "deferred", "output", "mcp", "web", "compaction", "finish", "report"}

ASSUME Mode \in {"none", "shadow", "protocol"}
ASSUME Planted \in {"none", "worker-mapping", "local-leak", "draw-both"}
ASSUME ReachesDeferred \in BOOLEAN
ASSUME \A i \in 1..Len(Kinds) : Kinds[i] \in HookKinds \cup {"local"}

Ids == 1..Len(Kinds)
\* The message that closes event i's card as failed at the turn's end, in
\* place of its deferred completion.
Closed(i) == Len(Kinds) + i
MessageIds == Ids \cup {Closed(i) : i \in Ids}
Shared(m) == m > Len(Kinds) \/ Kinds[m] # "local"
\* The deferred completions the TUI never reaches, closed at the turn's end.
Unreached == {i \in Ids : Kinds[i] = "deferred" /\ ~ReachesDeferred}

\* `s` with the closing message of each event in `set`, in event order.
RECURSIVE AppendClosed(_, _)
AppendClosed(s, set) ==
    IF set = {} THEN s
    ELSE LET i == CHOOSE j \in set : \A k \in set : j <= k
         IN AppendClosed(Append(s, Closed(i)), set \ {i})

\* The messages a delivery sends for the turn's events up to `n`, in order.
RECURSIVE MessagesUpTo(_)
MessagesUpTo(n) ==
    IF n = 0 THEN <<>>
    ELSE IF Shared(n) THEN Append(MessagesUpTo(n - 1), n) ELSE MessagesUpTo(n - 1)

AllMessages == MessagesUpTo(Len(Kinds))

IsPrefix(s, t) == Len(s) <= Len(t) /\ SubSeq(t, 1, Len(s)) = s

VARIABLES
    next,        \* The next event the turn emits.
    tuiQueue,    \* Messages on the TUI's in-memory queue, not read yet.
    socket,      \* Messages on the joiner's socket, not read yet.
    localQueue,  \* Local host events on the TUI's own queue, not drawn yet.
    tuiRead,     \* Messages the TUI read, in order.
    joinerRead,  \* Messages the joiner read, in order.
    drawn        \* How many times the TUI drew each event.

vars == <<next, tuiQueue, socket, localQueue, tuiRead, joinerRead, drawn>>

TypeOK ==
    /\ next \in 1..(Len(Kinds) + 1)
    /\ tuiQueue \in Seq(MessageIds)
    /\ socket \in Seq(Ids)
    /\ localQueue \in Seq(Ids)
    /\ tuiRead \in Seq(MessageIds)
    /\ joinerRead \in Seq(Ids)
    /\ drawn \in [Ids -> Nat]

Init ==
    /\ next = 1
    /\ tuiQueue = <<>>
    /\ socket = <<>>
    /\ localQueue = <<>>
    /\ tuiRead = <<>>
    /\ joinerRead = <<>>
    /\ drawn = [i \in Ids |-> 0]

\* Whether the TUI builds a message for event `i` on its in-memory queue.
TuiGetsMessage(i) ==
    /\ Mode # "none"
    /\ Shared(i)
    /\ ~(Planted = "worker-mapping" /\ Kinds[i] = "exec")
    /\ i \notin Unreached

\* The TUI's queue after event `i`: at the turn's end, the cards whose
\* deferred completion it never reached close as failed first.
TuiQueueAfter(i) ==
    LET closed == IF Mode # "none" /\ Kinds[i] = "finish" THEN AppendClosed(tuiQueue, Unreached) ELSE tuiQueue
    IN IF TuiGetsMessage(i) THEN Append(closed, i) ELSE closed

\* Whether the TUI draws event `i` from its worker events as the turn emits it.
DrawsFromWorker(i) ==
    /\ Shared(i)
    /\ Mode # "protocol" \/ Planted = "draw-both"

\* The turn emits event `next`: one delivery for a shared event, the TUI's own
\* queue for a local one.
Emit ==
    /\ next <= Len(Kinds)
    /\ LET i == next IN
        /\ tuiQueue' = TuiQueueAfter(i)
        /\ socket' = IF Shared(i) \/ Planted = "local-leak" THEN Append(socket, i) ELSE socket
        /\ localQueue' = IF Shared(i) THEN localQueue ELSE Append(localQueue, i)
        /\ drawn' = IF DrawsFromWorker(i) THEN [drawn EXCEPT ![i] = @ + 1] ELSE drawn
    /\ next' = next + 1
    /\ UNCHANGED <<tuiRead, joinerRead>>

\* The TUI reads the next message on its queue, and draws it in protocol mode.
TuiReads ==
    /\ tuiQueue # <<>>
    /\ LET i == Head(tuiQueue) IN
        /\ tuiRead' = Append(tuiRead, i)
        /\ drawn' = IF Mode = "protocol" /\ i \in Ids THEN [drawn EXCEPT ![i] = @ + 1] ELSE drawn
    /\ tuiQueue' = Tail(tuiQueue)
    /\ UNCHANGED <<next, socket, localQueue, joinerRead>>

\* The TUI draws the next local host event.
TuiDrawsLocal ==
    /\ localQueue # <<>>
    /\ drawn' = [drawn EXCEPT ![Head(localQueue)] = @ + 1]
    /\ localQueue' = Tail(localQueue)
    /\ UNCHANGED <<next, tuiQueue, socket, tuiRead, joinerRead>>

\* The joiner reads the next message on its socket.
JoinerReads ==
    /\ socket # <<>>
    /\ joinerRead' = Append(joinerRead, Head(socket))
    /\ socket' = Tail(socket)
    /\ UNCHANGED <<next, tuiQueue, localQueue, tuiRead, drawn>>

Next == Emit \/ TuiReads \/ TuiDrawsLocal \/ JoinerReads

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

\* The turn is emitted and every queue is read.
Done ==
    /\ next = Len(Kinds) + 1
    /\ tuiQueue = <<>>
    /\ socket = <<>>
    /\ localQueue = <<>>

\* The messages in `s` that carry a turn's facts. A local event that reached a
\* reader is LocalStaysLocal's case, not this rule's.
SharedOf(s) == SelectSeq(s, Shared)

SameMessages ==
    /\ IsPrefix(SharedOf(tuiRead), AllMessages)
    /\ IsPrefix(SharedOf(joinerRead), AllMessages)
    /\ Done => SharedOf(tuiRead) = SharedOf(joinerRead)

LocalStaysLocal ==
    /\ \A k \in 1..Len(joinerRead) : Shared(joinerRead[k])
    /\ \A k \in 1..Len(socket) : Shared(socket[k])

DrawnOnce ==
    /\ \A i \in Ids : drawn[i] <= 1
    /\ Done => \A i \in Ids : drawn[i] = 1

\* Witness: the turn is read in full, with every hook point's message read by
\* the joiner and a local event drawn, so the rules are not vacuous. Its config
\* must find it violated.
WitnessDone ==
    ~(/\ Done
      /\ \A h \in HookKinds : \E k \in 1..Len(joinerRead) : Kinds[joinerRead[k]] = h
      /\ \E i \in Ids : ~Shared(i) /\ drawn[i] = 1)
=============================================================================
