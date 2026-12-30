--------------------------- MODULE PendingCancel ---------------------------
(***************************************************************************)
(* Cancel, settle, and immediate-stop conflict outcomes for                *)
(* PendingCallScope in src/core/agent/runtime/orchestrator.zig.            *)
(*                                                                         *)
(* Note: this spec is written ahead of the product fix and is not landed   *)
(* in orchestrator.zig yet.                                                *)
(*                                                                         *)
(* Three started calls (1, 2, 3) begin running in PendingCallScope in      *)
(* call_index order. An optional fourth call (4) may remain unstarted in   *)
(* the trailing `later` slice. While the scope is active:                  *)
(*   - a running started call may finish in the background                 *)
(*     (running -> exited_unpolled);                                       *)
(*   - flushPendingCalls polls an exited_unpolled slot into finished       *)
(*     (reserving result_commit when hasCommit is TRUE) or observes        *)
(*     cancellation on a running slot (running -> cancelled);              *)
(*   - flushPendingCalls settles only the contiguous finished prefix       *)
(*     starting at pending_scope[1] (slots[0]), so a finished slot behind  *)
(*     a running or cancelled slot remains buffered;                       *)
(*   - resolveConflict(.immediate_stop) settles a single pending slot      *)
(*     directly into modelOutcomes in call_index order, preserving an      *)
(*     already-finished slot (slot.finished != null) and cancelling a      *)
(*     still-unpolled or running slot (it does not poll exited_unpolled);  *)
(*   - cancelAndPrepend cancels the scope at flushAllOrCancel,             *)
(*     syncForCall, or a serial-caller site. Under the fixed design it     *)
(*     polls exited_unpolled slots first, settles every finished slot as   *)
(*     "completed" (committing any reserved result_commit), records every  *)
(*     cancelled started slot as "aborted" in call_index order, cancels    *)
(*     any reserved/returned result_commit on cancelled slots, places only *)
(*     unstarted `later` calls into presentationOnly                       *)
(*     (cancelled_pending_calls), and empties pending_scope.               *)
(*                                                                         *)
(* Bug plants one defect; pending-cancel-check.sh names the invariant that *)
(* must catch each defect, plus a reachability witness for the reordered   *)
(* [running, finished, running] + unstarted case.                          *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS Bug

Calls == 1..4
StartedCalls == {1, 2, 3}
SlotStates == {"absent", "unstarted", "running", "exited_unpolled", "finished", "cancelled", "settled"}
CommitStates == {"none", "reserved", "committed", "cancelled"}
OutcomeKinds == {"completed", "aborted"}
Phases == {"active", "persisted", "done"}
CancelSites == {"none", "flushAllOrCancel", "syncForCall", "serial"}
Bugs == {"none", "drop_finished", "drop_tail_cancelled", "skip_poll_terminal", "conflict_overwrite"}

VARIABLES
    unstarted,           \* {} or {4}: optional trailing unstarted `later` call
    hasCommit,           \* [StartedCalls -> BOOLEAN]: whether a call reserves result_commit
    pending_scope,       \* sequence of started call_ids still held in PendingCallScope
    slotState,           \* [Calls -> SlotStates]
    commit,              \* [Calls -> CommitStates]
    wasTerminal,         \* [StartedCalls -> BOOLEAN]: reached exited_unpolled before cancel
    stoppedUnpolled,     \* [StartedCalls -> BOOLEAN]: stopped via immediate_stop while exited_unpolled
    cancelledAny,        \* PendingCallScope.cancelled_any
    modelOutcomes,       \* sequence of <<call_id, kind>> visible to the model next turn
    presentationOnly,    \* set of call_ids placed in cancelled_pending_calls
    phase,               \* "active", "persisted" (cancelled), or "done" (drained)
    cancelSite,          \* site that triggered cancelAndPrepend, or "none"
    sawReorderedCancel   \* witness latch: cancelled from [running, finished, running] + {4}

vars == <<unstarted, hasCommit, pending_scope, slotState, commit, wasTerminal,
          stoppedUnpolled, cancelledAny, modelOutcomes, presentationOnly,
          phase, cancelSite, sawReorderedCancel>>

Range(seq) == { seq[i] : i \in 1..Len(seq) }

InScope(c) == c \in Range(pending_scope)

RemoveFromSeq(seq, c) == SelectSeq(seq, LAMBDA x : x # c)

\* Insert <<c, k>> keeping existing entries with call_id <= c before it,
\* matching settleSlot's insertion sort into within_turn_suffix.
InsertOutcome(seq, c, k) ==
    LET before == SelectSeq(seq, LAMBDA e : e[1] <= c)
        after  == SelectSeq(seq, LAMBDA e : e[1] > c)
    IN  before \o << <<c, k>> >> \o after

InsertIf(seq, cond, c, k) ==
    IF cond THEN InsertOutcome(seq, c, k) ELSE seq

InsertBatch(seq, addSet, kindFn) ==
    LET s1 == InsertIf(seq, 1 \in addSet, 1, kindFn[1])
        s2 == InsertIf(s1,  2 \in addSet, 2, kindFn[2])
        s3 == InsertIf(s2,  3 \in addSet, 3, kindFn[3])
        s4 == InsertIf(s3,  4 \in addSet, 4, kindFn[4])
    IN  s4

IsTerminal == phase \in {"persisted", "done"}

-----------------------------------------------------------------------------

Init ==
    /\ Bug \in Bugs
    /\ unstarted \in {{}, {4}}
    /\ hasCommit \in [StartedCalls -> BOOLEAN]
    /\ pending_scope = <<1, 2, 3>>
    /\ slotState = [c \in Calls |->
           IF c \in StartedCalls THEN "running"
           ELSE IF c \in unstarted THEN "unstarted"
           ELSE "absent"]
    /\ commit = [c \in Calls |-> "none"]
    /\ wasTerminal = [c \in StartedCalls |-> FALSE]
    /\ stoppedUnpolled = [c \in StartedCalls |-> FALSE]
    /\ cancelledAny = FALSE
    /\ modelOutcomes = <<>>
    /\ presentationOnly = {}
    /\ phase = "active"
    /\ cancelSite = "none"
    /\ sawReorderedCancel = FALSE

\* A started running call completes in the background before being polled.
WorkerExit(c) ==
    /\ phase = "active"
    /\ c \in StartedCalls
    /\ InScope(c)
    /\ slotState[c] = "running"
    /\ slotState' = [slotState EXCEPT ![c] = "exited_unpolled"]
    /\ wasTerminal' = [wasTerminal EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<unstarted, hasCommit, pending_scope, commit, stoppedUnpolled,
                   cancelledAny, modelOutcomes, presentationOnly, phase,
                   cancelSite, sawReorderedCancel>>

\* flushPendingCalls polls a pending slot: exited_unpolled moves to finished
\* (reserving result_commit when hasCommit[c]); running may return Cancelled.
PollFinished(c) ==
    /\ phase = "active"
    /\ c \in StartedCalls
    /\ InScope(c)
    /\ slotState[c] = "exited_unpolled"
    /\ slotState' = [slotState EXCEPT ![c] = "finished"]
    /\ commit' = [commit EXCEPT ![c] = IF hasCommit[c] THEN "reserved" ELSE "none"]
    /\ UNCHANGED <<unstarted, hasCommit, pending_scope, wasTerminal, stoppedUnpolled,
                   cancelledAny, modelOutcomes, presentationOnly, phase,
                   cancelSite, sawReorderedCancel>>

PollCancelled(c) ==
    /\ phase = "active"
    /\ c \in StartedCalls
    /\ InScope(c)
    /\ slotState[c] = "running"
    /\ slotState' = [slotState EXCEPT ![c] = "cancelled"]
    /\ cancelledAny' = TRUE
    /\ UNCHANGED <<unstarted, hasCommit, pending_scope, commit, wasTerminal,
                   stoppedUnpolled, modelOutcomes, presentationOnly, phase,
                   cancelSite, sawReorderedCancel>>

\* flushPendingCalls settles only the head slot (slots[0]) when finished.
FlushHead ==
    /\ phase = "active"
    /\ Len(pending_scope) > 0
    /\ LET c == pending_scope[1] IN
       /\ slotState[c] = "finished"
       /\ pending_scope' = Tail(pending_scope)
       /\ slotState' = [slotState EXCEPT ![c] = "settled"]
       /\ commit' = [commit EXCEPT ![c] =
              IF commit[c] = "reserved" THEN "committed" ELSE commit[c]]
       /\ modelOutcomes' = InsertOutcome(modelOutcomes, c, "completed")
    /\ UNCHANGED <<unstarted, hasCommit, wasTerminal, stoppedUnpolled, cancelledAny,
                   presentationOnly, phase, cancelSite, sawReorderedCancel>>

\* resolveConflict(.immediate_stop) on a single pending slot before turn
\* cancellation. Under Bug = "conflict_overwrite", an already-finished slot is
\* overwritten with a cancelled result and its reserved result_commit leaks.
\* Matches the `if (slot.finished == null)` guard: already-finished slots are
\* preserved, while exited_unpolled slots are not polled or preserved here.
ResolveConflictImmediateStop(c) ==
    /\ phase = "active"
    /\ ~cancelledAny
    /\ c \in StartedCalls
    /\ InScope(c)
    /\ pending_scope' = RemoveFromSeq(pending_scope, c)
    /\ slotState' = [slotState EXCEPT ![c] = "settled"]
    /\ CASE slotState[c] = "finished" ->
              /\ IF Bug = "conflict_overwrite"
                 THEN /\ modelOutcomes' = InsertOutcome(modelOutcomes, c, "aborted")
                      /\ UNCHANGED commit
                 ELSE /\ modelOutcomes' = InsertOutcome(modelOutcomes, c, "completed")
                      /\ commit' = [commit EXCEPT ![c] =
                             IF commit[c] = "reserved" THEN "committed" ELSE commit[c]]
              /\ UNCHANGED stoppedUnpolled
         [] slotState[c] = "exited_unpolled" ->
              \* Does not poll exited_unpolled; only guards slot.finished == null.
              /\ modelOutcomes' = InsertOutcome(modelOutcomes, c, "aborted")
              /\ commit' = [commit EXCEPT ![c] =
                     IF hasCommit[c] THEN "cancelled" ELSE "none"]
              /\ stoppedUnpolled' = [stoppedUnpolled EXCEPT ![c] = TRUE]
         [] slotState[c] = "running" ->
              /\ modelOutcomes' = InsertOutcome(modelOutcomes, c, "aborted")
              /\ commit' = [commit EXCEPT ![c] =
                     IF hasCommit[c] THEN "cancelled" ELSE "none"]
              /\ UNCHANGED stoppedUnpolled
         [] slotState[c] = "cancelled" ->
              /\ modelOutcomes' = InsertOutcome(modelOutcomes, c, "aborted")
              /\ UNCHANGED <<commit, stoppedUnpolled>>
    /\ UNCHANGED <<unstarted, hasCommit, wasTerminal, cancelledAny,
                   presentationOnly, phase, cancelSite, sawReorderedCancel>>

\* cancelAndPrepend + interrupted-turn persistence at one of the three sites:
\*   - flushAllOrCancel: all calls started, scope non-empty;
\*   - syncForCall:      unstarted trailing call waiting, cancelledAny observed;
\*   - serial:           serial-caller interruption with trailing unstarted call.
CancelAndPersist(site) ==
    /\ phase = "active"
    /\ \/ (site = "flushAllOrCancel" /\ unstarted = {} /\ Len(pending_scope) > 0)
       \/ (site = "syncForCall" /\ unstarted = {4} /\ cancelledAny)
       \/ (site = "serial" /\ unstarted = {4})
    /\ LET polledState ==
               [c \in Calls |->
                   IF InScope(c) /\ slotState[c] = "exited_unpolled" /\ Bug # "skip_poll_terminal"
                   THEN "finished"
                   ELSE slotState[c]]
           polledCommit ==
               [c \in Calls |->
                   IF InScope(c) /\ slotState[c] = "exited_unpolled" /\ Bug # "skip_poll_terminal"
                   THEN IF hasCommit[c] THEN "reserved" ELSE "none"
                   ELSE commit[c]]
           finishedSet == { c \in Range(pending_scope) : polledState[c] = "finished" }
           cancelledSeq == SelectSeq(pending_scope, LAMBDA c : polledState[c] # "finished")
           cancelledSet == Range(cancelledSeq)
           laterSeq == IF 4 \in unstarted THEN <<4>> ELSE <<>>
           remaining == cancelledSeq \o laterSeq
           completedToAdd == IF Bug = "drop_finished" THEN {} ELSE finishedSet
           abortedToAdd ==
               IF Bug = "drop_tail_cancelled" THEN
                   IF site \in {"flushAllOrCancel", "syncForCall"} /\ Len(remaining) > 0
                   THEN {remaining[1]}
                   ELSE {}
               ELSE cancelledSet
           newPresentation ==
               IF Bug = "drop_tail_cancelled" THEN
                   IF site \in {"flushAllOrCancel", "syncForCall"}
                   THEN IF Len(remaining) > 1
                        THEN Range(SubSeq(remaining, 2, Len(remaining)))
                        ELSE {}
                   ELSE Range(remaining)
               ELSE unstarted
           outcomeKind ==
               [c \in Calls |-> IF c \in completedToAdd THEN "completed" ELSE "aborted"]
       IN
       /\ pending_scope' = <<>>
       /\ slotState' = [c \in Calls |->
              IF InScope(c) THEN "settled" ELSE slotState[c]]
       /\ commit' = [c \in Calls |->
              IF c \in completedToAdd THEN
                  IF polledCommit[c] = "reserved" THEN "committed" ELSE polledCommit[c]
              ELSE IF c \in finishedSet THEN
                  \* Bug = "drop_finished": cancelAllAndJoin drops the slot and cancels its commit.
                  IF polledCommit[c] = "reserved" THEN "cancelled" ELSE polledCommit[c]
              ELSE IF c \in cancelledSet THEN
                  IF polledState[c] # "cancelled" /\ hasCommit[c]
                  THEN "cancelled"
                  ELSE polledCommit[c]
              ELSE commit[c]]
       /\ modelOutcomes' = InsertBatch(modelOutcomes, completedToAdd \cup abortedToAdd, outcomeKind)
       /\ presentationOnly' = newPresentation
       /\ phase' = "persisted"
       /\ cancelSite' = site
       /\ sawReorderedCancel' =
              ( /\ pending_scope = <<1, 2, 3>>
                /\ slotState[1] = "running"
                /\ slotState[2] = "finished"
                /\ slotState[3] = "running"
                /\ unstarted = {4} )
    /\ UNCHANGED <<unstarted, hasCommit, wasTerminal, stoppedUnpolled, cancelledAny>>

\* All started calls settled cleanly with no trailing unstarted call or cancel.
FinishWithoutCancel ==
    /\ phase = "active"
    /\ pending_scope = <<>>
    /\ unstarted = {}
    /\ ~cancelledAny
    /\ phase' = "done"
    /\ UNCHANGED <<unstarted, hasCommit, pending_scope, slotState, commit,
                   wasTerminal, stoppedUnpolled, cancelledAny, modelOutcomes,
                   presentationOnly, cancelSite, sawReorderedCancel>>

Ended ==
    /\ IsTerminal
    /\ UNCHANGED vars

Next ==
    \/ \E c \in StartedCalls :
           \/ WorkerExit(c)
           \/ PollFinished(c)
           \/ PollCancelled(c)
           \/ ResolveConflictImmediateStop(c)
    \/ FlushHead
    \/ \E site \in {"flushAllOrCancel", "syncForCall", "serial"} :
           CancelAndPersist(site)
    \/ FinishWithoutCancel
    \/ Ended

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

OutcomeIndices(c) == { i \in 1..Len(modelOutcomes) : modelOutcomes[i][1] = c }

OutcomeIs(c, kind) ==
    \E i \in 1..Len(modelOutcomes) : modelOutcomes[i] = <<c, kind>>

TypeOK ==
    /\ unstarted \in {{}, {4}}
    /\ hasCommit \in [StartedCalls -> BOOLEAN]
    /\ pending_scope \in Seq(StartedCalls)
    /\ Len(pending_scope) <= 3
    /\ slotState \in [Calls -> SlotStates]
    /\ commit \in [Calls -> CommitStates]
    /\ wasTerminal \in [StartedCalls -> BOOLEAN]
    /\ stoppedUnpolled \in [StartedCalls -> BOOLEAN]
    /\ cancelledAny \in BOOLEAN
    /\ modelOutcomes \in Seq(Calls \X OutcomeKinds)
    /\ presentationOnly \subseteq Calls
    /\ phase \in Phases
    /\ cancelSite \in CancelSites
    /\ sawReorderedCancel \in BOOLEAN

\* Every started call appears exactly once in modelOutcomes.
EveryStartedHasExactlyOneOutcome ==
    IsTerminal =>
        \A c \in StartedCalls : Cardinality(OutcomeIndices(c)) = 1

\* No unstarted call leaks into modelOutcomes.
NoUnstartedInModel ==
    IsTerminal =>
        \A i \in 1..Len(modelOutcomes) : modelOutcomes[i][1] \in StartedCalls

\* Unstarted calls stay in presentationOnly and started calls never enter it.
NoUnstartedLostFromPresentation ==
    IsTerminal =>
        /\ unstarted \subseteq presentationOnly
        /\ StartedCalls \cap presentationOnly = {}

\* Any started call that finished before resolveConflict(.immediate_stop), or
\* exited before CancelAndPersist, completes as "completed".
FinishedPreservedAsCompleted ==
    IsTerminal =>
        \A c \in StartedCalls :
            (wasTerminal[c] /\ ~stoppedUnpolled[c]) => OutcomeIs(c, "completed")

\* modelOutcomes is strictly ascending by call_id.
OutcomesInCallOrder ==
    IsTerminal =>
        \A i \in 1..(Len(modelOutcomes) - 1) :
            modelOutcomes[i][1] < modelOutcomes[i + 1][1]

\* Every reserved result_commit is committed iff "completed", or cancelled.
CommitExactlyOnce ==
    IsTerminal =>
        \A c \in Calls :
            /\ commit[c] # "reserved"
            /\ commit[c] # "none" =>
                   /\ commit[c] \in {"committed", "cancelled"}
                   /\ (commit[c] = "committed" <=> OutcomeIs(c, "completed"))
            /\ (c \in StartedCalls /\ hasCommit[c] /\ OutcomeIs(c, "completed")) =>
                   commit[c] = "committed"

\* pending_scope is empty once persisted or finished.
ScopeEmptyAfterPersist ==
    IsTerminal => pending_scope = <<>>

\* Reachability witness (expected to be violated by the witness config):
\* cancelling [1=running, 2=finished, 3=running] with unstarted 4 produces
\* [1=aborted, 2=completed, 3=aborted] in call_index order and {4} only in
\* presentationOnly.
NoReorderedWitness ==
    ~( /\ phase = "persisted"
       /\ sawReorderedCancel
       /\ modelOutcomes = << <<1, "aborted">>, <<2, "completed">>, <<3, "aborted">> >>
       /\ presentationOnly = {4} )

=============================================================================
