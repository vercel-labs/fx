--------------------------- MODULE CompactionCancel ---------------------------
(***************************************************************************)
(* A turn whose first request compacts, as a person cancels it or fx       *)
(* crashes at any point. fx saves the turn, asks the model for the notes,  *)
(* asks one follow-up when they leave turns out, saves the summary,        *)
(* installs it, and sends the turn's request.                              *)
(*                                                                         *)
(* What must hold:                                                         *)
(*   PromptKept            the turn's prompt is in the session log however *)
(*                         the turn ends, and after a crash                *)
(*   FinishedKept          notes the model wrote whole are never thrown    *)
(*                         away: the summary they make is saved            *)
(*   CancelEndsInterrupted a cancelled turn ends as interrupted            *)
(*                                                                         *)
(* Code: the save as the turn starts (`persistPromptAtStart` in           *)
(* src/core/agent/runtime/orchestrator.zig), the follow-up                 *)
(* (src/core/compactor/summarize.zig), a whole reply under a cancel        *)
(* (src/core/agent/runtime/text_completion.zig), the commit                *)
(* (`compactWithProgress`, and in the TUI the main thread's save that a    *)
(* cancel does not end, `awaitHistoryPublicationLocked` in                 *)
(* src/core/agent/worker_runtime.zig), and the end of a turn whose loop    *)
(* returned the cancel as an error (`processQueuedPrompt`).                *)
(* tests/tla/drivers/compaction/cancel.test.ts runs `fx ask` along it;     *)
(* tests/e2e/tui-compaction-activity.test.ts cancels the TUI's.            *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    \* The turn reaches the log as it starts, before anything slow.
    SavesAtStart,
    \* A cancel ends only the follow-up, a reply the model ended stays
    \* whole, and a finished summary is saved.
    KeepsFinished,
    \* A cancel that reaches the turn as an error, as when the request is
    \* built, ends the turn as every cancel does.
    CancelsEndInterrupted

ASSUME {SavesAtStart, KeepsFinished, CancelsEndInterrupted} \subseteq BOOLEAN

Phases == {"notes", "followup", "summary", "installed", "build", "sent", "ended", "crashed"}
Running == Phases \ {"ended", "crashed"}

VARIABLES
    phase,       \* where the turn is; "notes" and "followup" wait on a model
    cancelled,   \* the person cancelled the turn
    notes,       \* "none", or "whole" once the first notes came back whole
    logPrompt,   \* the turn and its prompt are in the session log
    logSummary,  \* the summary is in the session log
    ending       \* how the log ends the turn: "open", "interrupted", "failed", "done"

vars == <<phase, cancelled, notes, logPrompt, logSummary, ending>>

TypeOK ==
    /\ phase \in Phases
    /\ cancelled \in BOOLEAN
    /\ notes \in {"none", "whole"}
    /\ logPrompt \in BOOLEAN
    /\ logSummary \in BOOLEAN
    /\ ending \in {"open", "interrupted", "failed", "done"}

\* The first notes request is out. The turn was saved first, or not.
Init ==
    /\ phase = "notes"
    /\ cancelled = FALSE
    /\ notes = "none"
    /\ logPrompt = SavesAtStart
    /\ logSummary = FALSE
    /\ ending = "open"

\* The person presses Esc, or quits.
Cancel ==
    /\ phase \in {"notes", "followup", "summary", "installed", "build"}
    /\ ~cancelled
    /\ cancelled' = TRUE
    /\ UNCHANGED <<phase, notes, logPrompt, logSummary, ending>>

\* The turn ends as cancelled: fx writes the whole turn, with its prompt.
EndInterrupted ==
    /\ logPrompt' = TRUE
    /\ ending' = "interrupted"
    /\ phase' = "ended"

\* The notes come back whole. fx asks a follow-up when they left turns out.
NotesBack ==
    /\ phase = "notes"
    /\ ~cancelled
    /\ notes' = "whole"
    /\ phase' \in {"followup", "summary"}
    /\ UNCHANGED <<cancelled, logPrompt, logSummary, ending>>

\* The notes end whole as the cancel comes. No follow-up goes out.
NotesBackCancelled ==
    /\ phase = "notes"
    /\ cancelled
    /\ KeepsFinished
    /\ notes' = "whole"
    /\ phase' = "summary"
    /\ UNCHANGED <<cancelled, logPrompt, logSummary, ending>>

\* The cancel stops the notes request before they are whole.
NotesCancelled ==
    /\ phase = "notes"
    /\ cancelled
    /\ EndInterrupted
    /\ UNCHANGED <<cancelled, notes, logSummary>>

\* The follow-up answers or fails; the first notes stand either way.
FollowUpEnds ==
    /\ phase = "followup"
    /\ ~cancelled
    /\ phase' = "summary"
    /\ UNCHANGED <<cancelled, notes, logPrompt, logSummary, ending>>

FollowUpCancelled ==
    /\ phase = "followup"
    /\ cancelled
    /\ IF KeepsFinished
       THEN /\ phase' = "summary"
            /\ UNCHANGED <<logPrompt, ending>>
       ELSE EndInterrupted
    /\ UNCHANGED <<cancelled, notes, logSummary>>

\* The summary is saved; the save keeps the turn after it.
Commit ==
    /\ phase = "summary"
    /\ IF cancelled /\ ~KeepsFinished
       THEN /\ EndInterrupted
            /\ UNCHANGED logSummary
       ELSE /\ logSummary' = TRUE
            /\ phase' = "installed"
            /\ UNCHANGED <<logPrompt, ending>>
    /\ UNCHANGED <<cancelled, notes>>

Install ==
    /\ phase = "installed"
    /\ phase' = "build"
    /\ UNCHANGED <<cancelled, notes, logPrompt, logSummary, ending>>

\* Building the request sees the cancel as an error. Without the rule, the
\* turn fails: the log ends a saved turn as failed, and holds nothing of one
\* never saved.
BuildCancelled ==
    /\ phase = "build"
    /\ cancelled
    /\ IF CancelsEndInterrupted
       THEN EndInterrupted
       ELSE /\ phase' = "ended"
            /\ ending' = IF logPrompt THEN "failed" ELSE "open"
            /\ UNCHANGED logPrompt
    /\ UNCHANGED <<cancelled, notes, logSummary>>

\* The turn is saved before its request goes out.
Send ==
    /\ phase = "build"
    /\ ~cancelled
    /\ phase' = "sent"
    /\ logPrompt' = TRUE
    /\ UNCHANGED <<cancelled, notes, logSummary, ending>>

Reply ==
    /\ phase = "sent"
    /\ phase' = "ended"
    /\ ending' = "done"
    /\ UNCHANGED <<cancelled, notes, logPrompt, logSummary>>

\* fx dies; the log keeps what it holds.
Crash ==
    /\ phase \in Running
    /\ phase' = "crashed"
    /\ UNCHANGED <<cancelled, notes, logPrompt, logSummary, ending>>

Next ==
    \/ Cancel \/ NotesBack \/ NotesBackCancelled \/ NotesCancelled
    \/ FollowUpEnds \/ FollowUpCancelled \/ Commit \/ Install
    \/ BuildCancelled \/ Send \/ Reply \/ Crash

Spec == Init /\ [][Next]_vars

PromptKept == phase \in {"ended", "crashed"} => logPrompt

FinishedKept == phase = "ended" /\ notes = "whole" => logSummary

CancelEndsInterrupted == phase = "ended" /\ cancelled => ending = "interrupted"

=============================================================================
