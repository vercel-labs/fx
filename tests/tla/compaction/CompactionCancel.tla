--------------------------- MODULE CompactionCancel ---------------------------
(***************************************************************************)
(* A turn whose first request compacts, as a person cancels it or fx       *)
(* crashes at any point. fx saves the turn, asks the model for the notes,  *)
(* asks one follow-up when they leave turns out, saves the summary,        *)
(* installs it, and starts the request's next attempt: it builds the       *)
(* request and sends it.                                                   *)
(*                                                                         *)
(* The provider decides whether building a request looks at the cancel:   *)
(* the Gateway's build returns it as an error, and the custom connections *)
(* and direct routes build theirs without looking. The request may also    *)
(* have shown a retry status before the compaction, as when it failed once *)
(* and was then refused for its size.                                      *)
(*                                                                         *)
(* What must hold:                                                         *)
(*   PromptKept            the turn's prompt is in the session log however *)
(*                         the turn ends, and after a crash                *)
(*   FinishedKept          notes the model wrote whole are never thrown    *)
(*                         away: the summary they make is saved            *)
(*   CancelEndsInterrupted a cancelled turn ends as interrupted            *)
(*   NothingSentAfterCancel no request is built or sent for a cancel that *)
(*                         came before the build began, on any provider    *)
(*   RecoveryNeverFailsOnCancel a cancelled turn never reports its        *)
(*                         request as failed                               *)
(*                                                                         *)
(* Code: the save as the turn starts (`persistPromptAtStart` in           *)
(* src/libfx/agent/runtime/orchestrator.zig), the follow-up                 *)
(* (src/libfx/compactor/summarize.zig), a whole reply under a cancel       *)
(* (src/libfx/agent/runtime/text_completion.zig), the commit                *)
(* (`compactWithProgress`, and in the TUI the main thread's save that a    *)
(* cancel does not end, `awaitHistoryPublicationLocked` in                 *)
(* src/libfx/agent/worker_runtime.zig), the cancel check at the head of     *)
(* each attempt and the step's error exit (`processQueuedPromptLoop`), and *)
(* the end of a turn whose loop returned the cancel as an error            *)
(* (`processQueuedPrompt`).                                                *)
(* tests/tla/drivers/compaction/cancel.test.ts runs `fx ask` along it on   *)
(* the Gateway and on a custom connection;                                 *)
(* tests/e2e/tui-compaction-activity.test.ts cancels the TUI's.            *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    \* The turn reaches the log as it starts, before anything slow.
    SavesAtStart,
    \* A cancel ends only the follow-up, a reply the model ended stays
    \* whole, and a finished summary is saved.
    KeepsFinished,
    \* A cancel that reaches the turn as an error, as when the Gateway's
    \* build sees it, ends the turn as every cancel does.
    CancelsEndInterrupted,
    \* Each attempt of the request looks at the cancel before it builds the
    \* request, so a cancel seen there builds and sends nothing.
    ChecksEachAttempt,
    \* A request that leaves the turn as an error while the cancel is set
    \* ends as cancelled.
    CancelEndsRecovery

ASSUME {SavesAtStart, KeepsFinished, CancelsEndInterrupted, ChecksEachAttempt, CancelEndsRecovery} \subseteq BOOLEAN

\* "gateway": the build returns a cancel as an error. "other": the build
\* does not look at the cancel.
Providers == {"gateway", "other"}
Phases == {"notes", "followup", "summary", "installed", "attempt", "build", "sent", "ended", "crashed"}
Running == Phases \ {"ended", "crashed"}

VARIABLES
    phase,       \* where the turn is; "notes" and "followup" wait on a model
    cancelled,   \* the person cancelled the turn
    cancelledAt, \* the phase the cancel came in, or "none"
    notes,       \* "none", or "whole" once the first notes came back whole
    logPrompt,   \* the turn and its prompt are in the session log
    logSummary,  \* the summary is in the session log
    ending,      \* how the log ends the turn: "open", "interrupted", "failed", "done"
    provider,    \* the provider the turn's requests go to
    recovery     \* the request's retry status: "none" shown, "shown", or
                 \* how it ended: "cancelled", "failed", "recovered"

vars == <<phase, cancelled, cancelledAt, notes, logPrompt, logSummary, ending, provider, recovery>>

TypeOK ==
    /\ phase \in Phases
    /\ cancelled \in BOOLEAN
    /\ cancelledAt \in Phases \cup {"none"}
    /\ notes \in {"none", "whole"}
    /\ logPrompt \in BOOLEAN
    /\ logSummary \in BOOLEAN
    /\ ending \in {"open", "interrupted", "failed", "done"}
    /\ provider \in Providers
    /\ recovery \in {"none", "shown", "cancelled", "failed", "recovered"}

\* The first notes request is out. The turn was saved first, or not.
Init ==
    /\ phase = "notes"
    /\ cancelled = FALSE
    /\ cancelledAt = "none"
    /\ notes = "none"
    /\ logPrompt = SavesAtStart
    /\ logSummary = FALSE
    /\ ending = "open"
    /\ provider \in Providers
    /\ recovery \in {"none", "shown"}

\* A shown status ends as `kind`; with none shown there is nothing to end.
Settle(kind) == IF recovery = "shown" THEN kind ELSE recovery

\* The person presses Esc, or quits.
Cancel ==
    /\ phase \in {"notes", "followup", "summary", "installed", "attempt", "build"}
    /\ ~cancelled
    /\ cancelled' = TRUE
    /\ cancelledAt' = phase
    /\ UNCHANGED <<phase, notes, logPrompt, logSummary, ending, provider, recovery>>

\* The turn ends as cancelled: fx writes the whole turn, with its prompt,
\* and ends the request as cancelled.
EndInterrupted ==
    /\ logPrompt' = TRUE
    /\ ending' = "interrupted"
    /\ phase' = "ended"
    /\ recovery' = Settle("cancelled")

\* The notes come back whole. fx asks a follow-up when they left turns out.
NotesBack ==
    /\ phase = "notes"
    /\ ~cancelled
    /\ notes' = "whole"
    /\ phase' \in {"followup", "summary"}
    /\ UNCHANGED <<cancelled, cancelledAt, logPrompt, logSummary, ending, provider, recovery>>

\* The notes end whole as the cancel comes. No follow-up goes out.
NotesBackCancelled ==
    /\ phase = "notes"
    /\ cancelled
    /\ KeepsFinished
    /\ notes' = "whole"
    /\ phase' = "summary"
    /\ UNCHANGED <<cancelled, cancelledAt, logPrompt, logSummary, ending, provider, recovery>>

\* The cancel stops the notes request before they are whole.
NotesCancelled ==
    /\ phase = "notes"
    /\ cancelled
    /\ EndInterrupted
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logSummary, provider>>

\* The follow-up answers or fails; the first notes stand either way.
FollowUpEnds ==
    /\ phase = "followup"
    /\ ~cancelled
    /\ phase' = "summary"
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logPrompt, logSummary, ending, provider, recovery>>

FollowUpCancelled ==
    /\ phase = "followup"
    /\ cancelled
    /\ IF KeepsFinished
       THEN /\ phase' = "summary"
            /\ UNCHANGED <<logPrompt, ending, recovery>>
       ELSE EndInterrupted
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logSummary, provider>>

\* The summary is saved; the save keeps the turn after it.
Commit ==
    /\ phase = "summary"
    /\ IF cancelled /\ ~KeepsFinished
       THEN /\ EndInterrupted
            /\ UNCHANGED logSummary
       ELSE /\ logSummary' = TRUE
            /\ phase' = "installed"
            /\ UNCHANGED <<logPrompt, ending, recovery>>
    /\ UNCHANGED <<cancelled, cancelledAt, notes, provider>>

\* The summary is installed, and the request's next attempt begins.
Install ==
    /\ phase = "installed"
    /\ phase' = "attempt"
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logPrompt, logSummary, ending, provider, recovery>>

\* The attempt sees the cancel before it builds anything.
AttemptCancelled ==
    /\ phase = "attempt"
    /\ cancelled
    /\ ChecksEachAttempt
    /\ EndInterrupted
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logSummary, provider>>

Build ==
    /\ phase = "attempt"
    /\ ~cancelled \/ ~ChecksEachAttempt
    /\ phase' = "build"
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logPrompt, logSummary, ending, provider, recovery>>

\* The Gateway's build returns the cancel as an error, which leaves the
\* step. Without the rules, the turn fails: the log ends a saved turn as
\* failed and holds nothing of one never saved; and the request's status
\* says failed.
BuildCancelled ==
    /\ phase = "build"
    /\ cancelled
    /\ provider = "gateway"
    /\ IF CancelsEndInterrupted
       THEN /\ logPrompt' = TRUE
            /\ ending' = "interrupted"
       ELSE /\ ending' = IF logPrompt THEN "failed" ELSE "open"
            /\ UNCHANGED logPrompt
    /\ phase' = "ended"
    /\ recovery' = Settle(IF CancelEndsRecovery THEN "cancelled" ELSE "failed")
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logSummary, provider>>

\* The turn is saved before its request goes out. Another provider's build
\* sends it under a cancel.
Send ==
    /\ phase = "build"
    /\ ~cancelled \/ provider = "other"
    /\ phase' = "sent"
    /\ logPrompt' = TRUE
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logSummary, ending, provider, recovery>>

\* The reply ends the turn. A cancel set by now ends the request's stream.
Reply ==
    /\ phase = "sent"
    /\ phase' = "ended"
    /\ ending' = IF cancelled THEN "interrupted" ELSE "done"
    /\ recovery' = Settle(IF cancelled THEN "cancelled" ELSE "recovered")
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logPrompt, logSummary, provider>>

\* fx dies; the log keeps what it holds.
Crash ==
    /\ phase \in Running
    /\ phase' = "crashed"
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logPrompt, logSummary, ending, provider, recovery>>

Next ==
    \/ Cancel \/ NotesBack \/ NotesBackCancelled \/ NotesCancelled
    \/ FollowUpEnds \/ FollowUpCancelled \/ Commit \/ Install
    \/ AttemptCancelled \/ Build \/ BuildCancelled \/ Send \/ Reply \/ Crash

Spec == Init /\ [][Next]_vars

PromptKept == phase \in {"ended", "crashed"} => logPrompt

FinishedKept == phase = "ended" /\ notes = "whole" => logSummary

CancelEndsInterrupted == phase = "ended" /\ cancelled => ending = "interrupted"

\* A cancel that comes while the request is built is the stream's to end.
NothingSentAfterCancel == phase \in {"build", "sent"} /\ cancelled => cancelledAt = "build"

RecoveryNeverFailsOnCancel == phase = "ended" /\ cancelled => recovery # "failed"

=============================================================================
