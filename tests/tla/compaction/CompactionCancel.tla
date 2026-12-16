--------------------------- MODULE CompactionCancel ---------------------------
(***************************************************************************)
(* A turn whose first request compacts, as a person cancels it or fx       *)
(* crashes at any point. fx saves the turn, asks the model for the notes,  *)
(* asks one follow-up when they leave turns out, saves the summary,        *)
(* installs it, and starts the request's next attempt: it builds the       *)
(* request and sends it.                                                   *)
(*                                                                         *)
(* The provider decides whether building a request looks at the cancel:   *)
(* the Gateway's build returns it, and the custom connections and direct   *)
(* routes build theirs without looking. The request may also have shown a  *)
(* retry status before the compaction, as when it failed once and was then *)
(* refused for its size.                                                   *)
(*                                                                         *)
(* With SaveFaults, the summary's save can also fail with an I/O fault     *)
(* (`session_adapter.writeMayHaveLanded`): some or all of its line may be  *)
(* in the log, and the session refuses every later write (D29, D40).       *)
(*                                                                         *)
(* What must hold:                                                         *)
(*   PromptKept            the turn's prompt is in the session log however *)
(*                         the turn ends, and after a crash                *)
(*   FinishedKept          notes the model wrote whole are never thrown    *)
(*                         away: the summary they make is saved, unless    *)
(*                         its save failed                                 *)
(*   CancelEndsInterrupted a cancelled turn ends as interrupted, unless    *)
(*                         the save failed first                           *)
(*   NothingSentAfterCancel no request is built or sent for a cancel that *)
(*                         came before the build began, on any provider    *)
(*   RecoveryNeverFailsOnCancel a cancelled turn never reports its        *)
(*                         request as failed, unless the save failed       *)
(*   FaultSaysReopen       a turn whose save failed tells the person to    *)
(*                         reopen the session: only a reopen reads what    *)
(*                         the log holds, and a retry in this process      *)
(*                         cannot save                                     *)
(*   NoWriteAfterFault     a turn with nothing else to save gets no other  *)
(*                         write: none can land, and its failure would     *)
(*                         hide the first. A turn that holds work of its   *)
(*                         own, such as a context note, still saves it as  *)
(*                         failed (`finishExecutionOnlyFailureIfNeeded`);  *)
(*                         that write fails with the fault's cause (D40),  *)
(*                         which the TUI's save notice names               *)
(*                                                                         *)
(* FaultHandling selects what fx does after the fault. "uncertain" is the  *)
(* design: the save reports `SessionPersistenceUncertain`, which the turn  *)
(* treats as a session write failure (`sessionWriteFailure`), and the      *)
(* compaction row says to reopen. "today" is fx before it: the raw fault   *)
(* reads as a plain failure, so the row says to try /compact again and the *)
(* turn tries to save itself as failed (`persistFailedTurnOnce`). The rest *)
(* are planted bugs: "label_only" says to reopen but still writes,         *)
(* "quiet_retry" writes nothing but says to try again, and "first_only"    *)
(* says to reopen after the fault but to try again after another           *)
(* compaction in the same process, as fx did before the record store       *)
(* asked whether the session still takes writes (`BlobHost.putRecord`).    *)
(*                                                                         *)
(* Code: the save as the turn starts (`persistPromptAtStart` in           *)
(* src/core/agent/runtime/orchestrator.zig), the follow-up                 *)
(* (src/core/compactor/summarize.zig), a whole reply under a cancel        *)
(* (src/core/agent/runtime/text_completion.zig), the commit                *)
(* (`compactWithProgress`, and in the TUI the main thread's save that a    *)
(* cancel does not end, `awaitHistoryPublicationLocked` in                 *)
(* src/core/agent/worker_runtime.zig), and the cancel check at the head of *)
(* each attempt, where a build that sees the cancel returns too, which     *)
(* ends the step as every cancel in it ends (`StepCancel` in               *)
(* `processQueuedPromptLoop`).                                             *)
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
    \* Each attempt of the request looks at the cancel before it builds the
    \* request, so a cancel seen there builds and sends nothing.
    ChecksEachAttempt,
    \* The summary's save can fail with an I/O fault.
    SaveFaults,
    \* What fx does after that fault; see the header.
    FaultHandling

ASSUME {SavesAtStart, KeepsFinished, ChecksEachAttempt, SaveFaults} \subseteq BOOLEAN
ASSUME FaultHandling \in {"uncertain", "today", "label_only", "quiet_retry", "first_only"}

\* "gateway": the build returns a cancel it sees. "other": the build does
\* not look at the cancel.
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
    recovery,    \* the request's retry status: "none" shown, "shown", or
                 \* how it ended: "cancelled", "failed", "recovered"
    faulted,     \* the summary's save failed with an I/O fault
    told,        \* what fx told the person after it: "none", "reopen", "retry"
    wroteAfterFault, \* fx tried another write for the turn after it
    work,        \* the turn holds steps or notes of its own to save
    again        \* another compaction ran in the same process after the fault

faultVars == <<faulted, told, wroteAfterFault, work, again>>
vars == <<phase, cancelled, cancelledAt, notes, logPrompt, logSummary, ending, provider, recovery, faulted, told, wroteAfterFault, work, again>>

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
    /\ faulted \in BOOLEAN
    /\ told \in {"none", "reopen", "retry"}
    /\ wroteAfterFault \in BOOLEAN
    /\ work \in BOOLEAN
    /\ again \in BOOLEAN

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
    /\ faulted = FALSE
    /\ told = "none"
    /\ wroteAfterFault = FALSE
    /\ work \in BOOLEAN
    /\ again = FALSE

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

\* The summary's save fails with an I/O fault, which ends the turn
\* (`compactWithProgress`, then the error branch of `processQueuedPrompt`):
\* the log may hold all, part, or none of its line, and it ends the turn as
\* it was, since no later write can land. A finished summary is saved even
\* after a cancel, so the fault can come then too.
SaveFault ==
    /\ SaveFaults
    /\ phase = "summary"
    /\ ~(cancelled /\ ~KeepsFinished)
    /\ faulted' = TRUE
    /\ logSummary' \in BOOLEAN
    /\ phase' = "ended"
    /\ recovery' = Settle("failed")
    /\ told' = IF FaultHandling \in {"uncertain", "label_only", "first_only"} THEN "reopen" ELSE "retry"
    /\ wroteAfterFault' = (work \/ FaultHandling \in {"today", "label_only"})
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logPrompt, ending, provider, work, again>>

\* Another compaction in the same process after the fault, a second
\* /compact or the next turn's own: the session refuses its record and
\* summary writes (D40), so it saves nothing and says what the first said.
CompactAgain ==
    /\ phase = "ended"
    /\ faulted
    /\ ~again
    /\ again' = TRUE
    /\ told' = IF FaultHandling = "first_only" THEN "retry" ELSE told
    /\ UNCHANGED <<phase, cancelled, cancelledAt, notes, logPrompt, logSummary, ending, provider, recovery, faulted, wroteAfterFault, work>>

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

\* The Gateway's build returns the cancel, and the attempt starts again,
\* whose check ends the step.
BuildCancelled ==
    /\ phase = "build"
    /\ cancelled
    /\ provider = "gateway"
    /\ phase' = "attempt"
    /\ UNCHANGED <<cancelled, cancelledAt, notes, logPrompt, logSummary, ending, provider, recovery>>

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
    \/ /\ \/ Cancel \/ NotesBack \/ NotesBackCancelled \/ NotesCancelled
          \/ FollowUpEnds \/ FollowUpCancelled \/ Commit \/ Install
          \/ AttemptCancelled \/ Build \/ BuildCancelled \/ Send \/ Reply \/ Crash
       /\ UNCHANGED faultVars
    \/ SaveFault
    \/ CompactAgain

Spec == Init /\ [][Next]_vars

PromptKept == phase \in {"ended", "crashed"} => logPrompt

FinishedKept == phase = "ended" /\ notes = "whole" /\ ~faulted => logSummary

CancelEndsInterrupted == phase = "ended" /\ cancelled /\ ~faulted => ending = "interrupted"

\* A cancel that comes while the request is built is the stream's to end.
NothingSentAfterCancel == phase \in {"build", "sent"} /\ cancelled => cancelledAt = "build"

RecoveryNeverFailsOnCancel == phase = "ended" /\ cancelled /\ ~faulted => recovery # "failed"

FaultSaysReopen == phase = "ended" /\ faulted => told = "reopen"

NoWriteAfterFault == wroteAfterFault => work

=============================================================================
