------------------------------- MODULE AcpEof -------------------------------
(***************************************************************************)
(* ACP server read-loop end of input (stdin EOF) racing an active prompt   *)
(* thread that starts an outbound client request (permission, host tool,   *)
(* or libfx journal flush), plus session/cancel, session/close, and        *)
(* session/load (src/acp/server.zig, src/acp/prompt.zig).                  *)
(*                                                                         *)
(* Read loop (main thread) and prompt worker thread share `outbound_mutex` *)
(* protecting `outboundClosed`, `reqStatus`, and `cancelFlag`.             *)
(*                                                                         *)
(* Designs:                                                                *)
(*   "current"  - handleCancel(&state, false) marks only existing entries  *)
(*                in pending_outbound; beginOutboundRequest has no closed  *)
(*                check; reapActivePrompt joins unboundedly.               *)
(*   "design-a" - handleEof sets outboundClosed = TRUE under mutex;        *)
(*                beginOutboundRequest refuses when outboundClosed or      *)
(*                session cancelFlag is set (checked under outbound_mutex).*)
(*   "design-b" - reapActivePrompt waits up to D, then re-sweeps           *)
(*                cancelPendingOutbound in a loop until the thread exits.  *)
(*                                                                         *)
(* Mutants:                                                                *)
(*   "none"         - faithful to Design.                                  *)
(*   "no-check"     - Design A sets outboundClosed on EOF, but begin does  *)
(*                    not check it.                                        *)
(*   "unlocked"     - Design A checks outboundClosed before taking the     *)
(*                    lock, then inserts under the lock.                   *)
(*   "cancel-latch" - Design A sets outboundClosed = TRUE on session/cancel*)
(*                    as well as on EOF.                                   *)
(*   "b-no-loop"    - Design B sweeps pending_outbound only once after D.  *)
(*   "drop-answered" - callHostTool as main had it: the prompt that wakes  *)
(*                    to an answer ends the turn cancelled when the cancel *)
(*                    flag is set, though the answer came before the cancel.*)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Design,   \* "current" | "design-a" | "design-b"
          Mutant,   \* "none" | "no-check" | "unlocked" | "cancel-latch" | "b-no-loop" | "drop-answered" | "eof-cancels" | "eof-closes-cancelled"
          Class,    \* "all" | "ideal" | "nonideal"
          Host      \* "fx_acp": the `fx acp` process, which has a closer | "libfx": the server inside a host's process

ReqKinds == {"permission", "host_tool", "journal"}

VARIABLES readerPhase,     \* "reading" | "close_reap" | "eof_cancelling" | "eof_reaping" | "exited"
          promptPhase,     \* "idle" | "running" | "decided_to_ask" | "checked_unlocked"
                           \* | "waiting" | "finished_done" | "finished_cancelled"
          reqKind,         \* "none" \cup ReqKinds
          reqStatus,       \* "none" | "open" | "answered" | "cancelled"
          clientAlive,     \* BOOLEAN: FALSE once stdin hits EOF
          cancelFlag,      \* BOOLEAN: active_session.cancel_flag
          outboundClosed,  \* BOOLEAN: Design A latch set permanently at EOF
          sweepArmed,      \* BOOLEAN: Design B bounded reap timer+loop active
          sweepsLeft,      \* 0..2: remaining sweeps allowed in Design B ("b-no-loop" has 1)
          savedOutcome,    \* "none" | "completed" | "cancelled"
          rejectedOpen,    \* BOOLEAN: TRUE if an open-connection request was refused as closed
          turnsStarted,    \* 0..2: bounded number of prompts in a trace
          eofDuringTurn    \* BOOLEAN: stdin hit EOF while a prompt ran

vars == <<readerPhase, promptPhase, reqKind, reqStatus, clientAlive, cancelFlag,
          outboundClosed, sweepArmed, sweepsLeft, savedOutcome, rejectedOpen, turnsStarted,
          eofDuringTurn>>

TypeOK ==
    /\ readerPhase \in {"reading", "close_reap", "eof_cancelling", "eof_reaping", "exited"}
    /\ promptPhase \in {"idle", "running", "decided_to_ask", "checked_unlocked",
                        "waiting", "finished_done", "finished_cancelled"}
    /\ reqKind \in ({"none"} \cup ReqKinds)
    /\ reqStatus \in {"none", "open", "answered", "cancelled"}
    /\ clientAlive \in BOOLEAN
    /\ cancelFlag \in BOOLEAN
    /\ outboundClosed \in BOOLEAN
    /\ sweepArmed \in BOOLEAN
    /\ sweepsLeft \in 0..2
    /\ savedOutcome \in {"none", "completed", "cancelled", "open"}
    /\ rejectedOpen \in BOOLEAN
    /\ turnsStarted \in 0..2
    /\ eofDuringTurn \in BOOLEAN

Init ==
    /\ readerPhase = "reading"
    /\ promptPhase = "idle"
    /\ reqKind = "none"
    /\ reqStatus = "none"
    /\ clientAlive = TRUE
    /\ cancelFlag = FALSE
    /\ outboundClosed = FALSE
    /\ sweepArmed = FALSE
    /\ sweepsLeft = 0
    /\ savedOutcome = "none"
    /\ rejectedOpen = FALSE
    /\ turnsStarted = 0
    /\ eofDuringTurn = FALSE

\* Client sends session/prompt while reading and no prompt is active.
StartPrompt ==
    /\ readerPhase = "reading"
    /\ promptPhase \in {"idle", "finished_done", "finished_cancelled"}
    /\ turnsStarted < 2
    /\ promptPhase' = "running"
    /\ cancelFlag' = FALSE
    /\ reqKind' = "none"
    /\ reqStatus' = "none"
    /\ savedOutcome' = "none"
    /\ turnsStarted' = turnsStarted + 1
    /\ UNCHANGED <<readerPhase, clientAlive, outboundClosed, sweepArmed, sweepsLeft, rejectedOpen, eofDuringTurn>>

\* Prompt decides to ask the client (permission, host tool, or journal flush).
\* Represents entering requestAcpPermission / callHostTool / flushJournal before locking outbound_mutex.
DecideToAsk(k) ==
    /\ readerPhase # "exited"
    /\ Class /= "ideal" \/ clientAlive
    /\ promptPhase = "running"
    /\ ~cancelFlag
    /\ k \in ReqKinds
    /\ promptPhase' = "decided_to_ask"
    /\ reqKind' = k
    /\ UNCHANGED <<readerPhase, reqStatus, clientAlive, cancelFlag, outboundClosed,
                   sweepArmed, sweepsLeft, savedOutcome, rejectedOpen, turnsStarted, eofDuringTurn>>

\* Non-atomic mutant: reads outboundClosed before acquiring outbound_mutex.
CheckUnlocked ==
    /\ readerPhase # "exited"
    /\ Design = "design-a" /\ Mutant = "unlocked"
    /\ promptPhase = "decided_to_ask"
    /\ IF outboundClosed
       THEN /\ promptPhase' = "finished_cancelled"
            /\ savedOutcome' = "cancelled"
            /\ reqKind' = "none"
            /\ reqStatus' = "none"
       ELSE /\ promptPhase' = "checked_unlocked"
            /\ savedOutcome' = savedOutcome
            /\ reqKind' = reqKind
            /\ reqStatus' = reqStatus
    /\ UNCHANGED <<readerPhase, clientAlive, cancelFlag, outboundClosed,
                   sweepArmed, sweepsLeft, rejectedOpen, turnsStarted, eofDuringTurn>>

\* Prompt inserts the outbound request under outbound_mutex and waits in awaitOutboundResponse.
BeginOutbound ==
    /\ readerPhase # "exited"
    /\ (promptPhase = "decided_to_ask" /\ ~(Design = "design-a" /\ Mutant = "unlocked"))
       \/ (promptPhase = "checked_unlocked" /\ Design = "design-a" /\ Mutant = "unlocked")
    /\ LET refuseAsClosed ==
               /\ Design = "design-a"
               /\ Mutant /= "no-check"
               /\ Mutant /= "unlocked"
               /\ (outboundClosed \/ cancelFlag)
       IN IF refuseAsClosed
          THEN /\ IF clientAlive /\ ~cancelFlag
                  THEN rejectedOpen' = TRUE
                  ELSE rejectedOpen' = rejectedOpen
               /\ promptPhase' = "finished_cancelled"
               /\ savedOutcome' = "cancelled"
               /\ reqKind' = "none"
               /\ reqStatus' = "none"
          ELSE /\ promptPhase' = "waiting"
               /\ reqStatus' = "open"
               /\ rejectedOpen' = rejectedOpen
               /\ savedOutcome' = savedOutcome
               /\ reqKind' = reqKind
    /\ UNCHANGED <<readerPhase, clientAlive, cancelFlag, outboundClosed,
                   sweepArmed, sweepsLeft, turnsStarted, eofDuringTurn>>

\* Client answers the waiting outbound request (only possible while stdin is open).
ClientAnswer ==
    /\ readerPhase # "exited"
    /\ clientAlive
    /\ readerPhase = "reading"
    /\ promptPhase = "waiting"
    /\ reqStatus = "open"
    /\ reqStatus' = "answered"
    /\ UNCHANGED <<readerPhase, promptPhase, reqKind, clientAlive, cancelFlag,
                   outboundClosed, sweepArmed, sweepsLeft, savedOutcome, rejectedOpen, turnsStarted, eofDuringTurn>>

\* Prompt resumes after outbound response arrives (answered or cancelled). A
\* cancel marks only requests nobody answered, so an answered one is a finished
\* result the prompt keeps even when the cancel flag is set; the turn then ends
\* at its next flag check (PromptObserveCancel). The mutant is main's old rule:
\* it also ends the turn cancelled when the flag is set, and drops the answer.
ResumeAfterResponse ==
    /\ readerPhase # "exited"
    /\ promptPhase = "waiting"
    /\ reqStatus \in {"answered", "cancelled"}
    /\ IF reqStatus = "cancelled" \/ (Mutant = "drop-answered" /\ cancelFlag)
       THEN /\ promptPhase' = "finished_cancelled"
            /\ savedOutcome' = "cancelled"
       ELSE /\ promptPhase' = "running"
            /\ savedOutcome' = savedOutcome
    /\ reqStatus' = "none"
    /\ reqKind' = "none"
    /\ UNCHANGED <<readerPhase, clientAlive, cancelFlag, outboundClosed,
                   sweepArmed, sweepsLeft, rejectedOpen, turnsStarted, eofDuringTurn>>

\* Prompt observes cancelFlag while running (without waiting on outbound).
PromptObserveCancel ==
    /\ readerPhase # "exited"
    /\ promptPhase \in {"running", "decided_to_ask"}
    /\ cancelFlag
    /\ promptPhase' = "finished_cancelled"
    /\ savedOutcome' = "cancelled"
    /\ reqKind' = "none"
    /\ reqStatus' = "none"
    /\ UNCHANGED <<readerPhase, clientAlive, cancelFlag, outboundClosed,
                   sweepArmed, sweepsLeft, rejectedOpen, turnsStarted, eofDuringTurn>>

\* Prompt finishes normally when not cancelled.
PromptFinishDone ==
    /\ readerPhase # "exited"
    /\ promptPhase = "running"
    /\ ~cancelFlag
    /\ promptPhase' = "finished_done"
    /\ savedOutcome' = "completed"
    /\ UNCHANGED <<readerPhase, reqKind, reqStatus, clientAlive, cancelFlag,
                   outboundClosed, sweepArmed, sweepsLeft, rejectedOpen, turnsStarted, eofDuringTurn>>

\* Client sends session/cancel while reading.
SessionCancel ==
    /\ readerPhase = "reading"
    /\ cancelFlag' = (promptPhase \in {"running", "decided_to_ask", "checked_unlocked", "waiting"})
    /\ IF reqStatus = "open"
       THEN reqStatus' = "cancelled"
       ELSE reqStatus' = reqStatus
    /\ IF Design = "design-a" /\ Mutant = "cancel-latch"
       THEN outboundClosed' = TRUE
       ELSE outboundClosed' = outboundClosed
    /\ UNCHANGED <<readerPhase, promptPhase, reqKind, clientAlive,
                   sweepArmed, sweepsLeft, savedOutcome, rejectedOpen, turnsStarted, eofDuringTurn>>

\* Client sends session/close or session/load while reading -> cancelAndReapActivePrompt.
SessionCloseOrLoadStart ==
    /\ readerPhase = "reading"
    /\ readerPhase' = "close_reap"
    /\ cancelFlag' = (promptPhase \in {"running", "decided_to_ask", "checked_unlocked", "waiting"})
    /\ IF reqStatus = "open"
       THEN reqStatus' = "cancelled"
       ELSE reqStatus' = reqStatus
    /\ IF Design = "design-b"
       THEN /\ sweepArmed' = TRUE
            /\ sweepsLeft' = IF Mutant = "b-no-loop" THEN 1 ELSE 2
       ELSE /\ sweepArmed' = sweepArmed
            /\ sweepsLeft' = sweepsLeft
    /\ UNCHANGED <<promptPhase, reqKind, clientAlive, outboundClosed,
                   savedOutcome, rejectedOpen, turnsStarted, eofDuringTurn>>

SessionCloseOrLoadDone ==
    /\ readerPhase = "close_reap"
    /\ promptPhase \in {"idle", "finished_done", "finished_cancelled"}
    /\ readerPhase' = "reading"
    /\ promptPhase' = "idle"
    /\ cancelFlag' = FALSE
    /\ sweepArmed' = FALSE
    /\ sweepsLeft' = 0
    /\ savedOutcome' = "none"
    /\ UNCHANGED <<reqKind, reqStatus, clientAlive, outboundClosed,
                   rejectedOpen, turnsStarted, eofDuringTurn>>

PromptRuns == promptPhase \in {"running", "decided_to_ask", "checked_unlocked", "waiting"}

\* Stdin hits EOF (may happen at any step while reading). In `fx acp`, the end
\* of input while a prompt runs closes fx: the closer saves the turn's request
\* marked clean and fx ends at once, so the turn stays open for the next
\* launch (server.zig endOfInput, tests/tla/recovery/HeadlessClose.tla
\* CloseResumes). A prompt the client already cancelled closes the same way,
\* but the close writes its cancel mark, so it ends cancelled and nothing
\* continues it (D108, HeadlessClose.tla CloseKeepsCancel); fx no longer
\* waits for that prompt's own end, which can take as long as its slowest
\* tool. Inside libfx, whose process is the host's, and with no prompt
\* running, the end of input cancels and reaps as before. Mutant
\* eof-cancels: `fx acp` cancels too, as fx before the close did. Mutant
\* eof-closes-cancelled: the close keeps a prompt the client cancelled open,
\* with no mark.
EofReadLoop ==
    /\ Class /= "ideal"
    /\ readerPhase = "reading"
    /\ clientAlive' = FALSE
    /\ eofDuringTurn' = (PromptRuns /\ ~cancelFlag)
    /\ IF Host = "fx_acp" /\ PromptRuns /\ Mutant # "eof-cancels"
       THEN /\ readerPhase' = "exited"
            /\ savedOutcome' = IF cancelFlag /\ Mutant # "eof-closes-cancelled"
                                THEN "cancelled" ELSE "open"
       ELSE /\ readerPhase' = "eof_cancelling"
            /\ UNCHANGED savedOutcome
    /\ UNCHANGED <<promptPhase, reqKind, reqStatus, cancelFlag, outboundClosed,
                   sweepArmed, sweepsLeft, rejectedOpen, turnsStarted>>

\* Ideal-class clean quit when idle (for simulate-ideal).
CleanShutdown ==
    /\ readerPhase = "reading"
    /\ promptPhase \in {"idle", "finished_done", "finished_cancelled"}
    /\ clientAlive' = FALSE
    /\ readerPhase' = "eof_cancelling"
    /\ UNCHANGED <<promptPhase, reqKind, reqStatus, cancelFlag, outboundClosed,
                   sweepArmed, sweepsLeft, savedOutcome, rejectedOpen, turnsStarted, eofDuringTurn>>

\* handleCancel(&state, false) runs once after read loop exits on EOF, then enters reapActivePrompt.
EofHandleCancel ==
    /\ readerPhase = "eof_cancelling"
    /\ readerPhase' = "eof_reaping"
    /\ cancelFlag' = TRUE
    /\ IF reqStatus = "open"
       THEN reqStatus' = "cancelled"
       ELSE reqStatus' = reqStatus
    /\ IF Design = "design-a"
       THEN outboundClosed' = TRUE
       ELSE outboundClosed' = outboundClosed
    /\ IF Design = "design-b"
       THEN /\ sweepArmed' = TRUE
            /\ sweepsLeft' = IF Mutant = "b-no-loop" THEN 1 ELSE 2
       ELSE /\ sweepArmed' = FALSE
            /\ sweepsLeft' = 0
    /\ UNCHANGED <<promptPhase, reqKind, clientAlive, savedOutcome, rejectedOpen, turnsStarted, eofDuringTurn>>

\* Design B bounded join timeout fires during eof_reaping and re-sweeps pending_outbound.
\* In design-b it repeats in a loop until the prompt thread finishes; in mutant b-no-loop
\* it sweeps only once and stops arming.
ReapTimeoutSweep ==
    /\ Design = "design-b"
    /\ readerPhase \in {"eof_reaping", "close_reap"}
    /\ sweepArmed
    /\ sweepsLeft > 0
    /\ IF reqStatus = "open"
       THEN reqStatus' = "cancelled"
       ELSE reqStatus' = reqStatus
    /\ IF Mutant = "b-no-loop"
       THEN /\ sweepsLeft' = 0
            /\ sweepArmed' = FALSE
       ELSE /\ sweepsLeft' = sweepsLeft
            /\ sweepArmed' = TRUE
    /\ UNCHANGED <<readerPhase, promptPhase, reqKind, clientAlive, cancelFlag,
                   outboundClosed, savedOutcome, rejectedOpen, turnsStarted, eofDuringTurn>>

\* reapActivePrompt(self, true) joins once prompt thread is done -> process exits.
ReapFinishExit ==
    /\ readerPhase = "eof_reaping"
    /\ promptPhase \in {"idle", "finished_done", "finished_cancelled"}
    /\ readerPhase' = "exited"
    /\ sweepArmed' = FALSE
    /\ UNCHANGED <<promptPhase, reqKind, reqStatus, clientAlive, cancelFlag,
                   outboundClosed, sweepsLeft, savedOutcome, rejectedOpen, turnsStarted, eofDuringTurn>>

Done ==
    /\ readerPhase = "exited"
    /\ UNCHANGED vars

Next ==
    \/ StartPrompt
    \/ \E k \in ReqKinds : DecideToAsk(k)
    \/ CheckUnlocked
    \/ BeginOutbound
    \/ ClientAnswer
    \/ ResumeAfterResponse
    \/ PromptObserveCancel
    \/ PromptFinishDone
    \/ SessionCancel
    \/ SessionCloseOrLoadStart
    \/ SessionCloseOrLoadDone
    \/ EofReadLoop
    \/ CleanShutdown
    \/ EofHandleCancel
    \/ ReapTimeoutSweep
    \/ ReapFinishExit
    \/ Done

Spec == Init /\ [][Next]_vars

FairSpec ==
    Spec
    /\ WF_vars(CheckUnlocked)
    /\ WF_vars(BeginOutbound)
    /\ WF_vars(ResumeAfterResponse)
    /\ WF_vars(PromptObserveCancel)
    /\ WF_vars(SessionCloseOrLoadDone)
    /\ WF_vars(EofHandleCancel)
    /\ WF_vars(ReapTimeoutSweep)
    /\ WF_vars(ReapFinishExit)
    /\ WF_vars(ClientAnswer)

-----------------------------------------------------------------------------
(* Invariants & Properties *)

\* After EOF (or close/load cancel-and-reap), no outbound request can sit
\* open without an active bounded sweep to cancel it.
NoWaitAfterEof ==
    (readerPhase \in {"eof_reaping", "close_reap"} /\ promptPhase = "waiting" /\ reqStatus = "open") =>
        (sweepArmed /\ sweepsLeft > 0)

\* Stronger Design A property: once EOF closed the registry, no new outbound
\* request enters waiting at all.
NoNewOutboundAfterEof ==
    (readerPhase = "eof_reaping") => ~(promptPhase = "waiting" /\ reqStatus = "open")

\* Before EOF, an uncancelled outbound request is never refused as closed.
ClientStillServed ==
    ~rejectedOpen

\* Any turn that ends by observing cancel persists outcome "cancelled".
CancelledTurnSaved ==
    (promptPhase = "finished_cancelled") => (savedOutcome = "cancelled")

\* A request the client answered before the cancel never ends the turn cancelled
\* at the step that reads it: the prompt keeps the finished result and ends at its
\* next flag check. A cancel marks only unanswered requests, so `answered` always
\* means the answer came first.
AnsweredNeverEndsCancelled ==
    [][(promptPhase = "waiting" /\ reqStatus = "answered") => promptPhase' /= "finished_cancelled"]_vars

\* In `fx acp`, a prompt that runs when the client's input ends is left open,
\* saved clean, for the next launch to continue, unless the client cancelled
\* it.
EofLeavesRunningTurnOpen ==
    (Host = "fx_acp" /\ eofDuringTurn /\ readerPhase = "exited") => savedOutcome = "open"

\* A prompt the client cancelled is never left open for a launch to continue
\* (tests/tla/recovery/Resume.tla CancelNeverResumes).
CancelledNeverLeftOpen ==
    (savedOutcome = "open") => ~cancelFlag

\* After EOF, the process always reaches exited.
BoundedExit ==
    (~clientAlive) ~> (readerPhase = "exited")

\* Every outbound waiter after EOF eventually leaves waiting as cancelled.
WaitersEndCancelled ==
    []((readerPhase = "eof_reaping" /\ promptPhase = "waiting") =>
        <> (promptPhase = "finished_cancelled"))

=============================================================================
