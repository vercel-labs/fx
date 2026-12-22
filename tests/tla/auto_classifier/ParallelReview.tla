---------------------------- MODULE ParallelReview ----------------------------
(***************************************************************************)
(* Step-scoped parallel pre-step automatic permission review pool          *)
(* (src/core/agent/runtime/step_review_pool.zig,                           *)
(* src/core/agent/runtime/tool_admission.zig TurnReviewCache,              *)
(* src/core/tooling/tool_admission.zig computeEvidenceDigest, and          *)
(* src/core/agent/runtime/orchestrator.zig).                               *)
(*                                                                         *)
(* Up to MaxConcurrent pure workers pull queued review slots for a single  *)
(* step while ~closed. Each worker reserves a budget slot only when        *)
(* unavailable + reserved + 1 < MaxTurnReviews, leaving at least one slot  *)
(* free for the turn thread (shell interact, file mutations, rechecks). A  *)
(* reservation is released on clear, refreshable 401, or cancel, and       *)
(* committed into unavailable on an unavailable outcome. The turn thread   *)
(* starts and finishes non-atomically (TurnStart / TurnFinish); when       *)
(* unavailable + reserved reaches MaxTurnReviews while workers hold slots, *)
(* TurnReclaim closes and joins the pool before the turn thread starts so  *)
(* speculative workers never starve it. A captured clear is accepted only  *)
(* when its captured evidence epoch matches currentEpoch. Before any       *)
(* closing save, CancelAndJoin sets closed and joins every worker.         *)
(*                                                                         *)
(* Design "design" is fx. Each other Design plants one defect:             *)
(*   no-reserve           workers dispatch without reserving budget        *)
(*   no-release           workers leak reservations on clear/401/cancel    *)
(*   no-reclaim           turn thread never reclaims worker slots at cap   *)
(*   stale-clear          turn thread accepts a clear after epoch drift    *)
(*   save-while-inflight  closing save runs while workers are still active *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxConcurrent,   \* max_concurrent_reviews (8 in code)
    MaxTurnReviews,  \* max_turn_unavailable_reviews (64 in code)
    Calls,           \* set of eligible tool calls in one step
    Epochs,          \* evidence/policy epochs, e.g. {1, 2}
    Design

Designs == {"design", "no-reserve", "no-release", "no-reclaim", "stale-clear", "save-while-inflight"}
SlotStates == {"queued", "running", "ready_clear", "ready_unavail", "ready_401", "skipped", "cancelled", "consumed"}

VARIABLES
    slot,              \* [Calls -> SlotStates]
    capturedEpoch,     \* [Calls -> Epochs]
    currentEpoch,      \* current evidence/policy epoch
    unavailable,       \* committed unavailable reviews this turn
    reserved,          \* reservations currently held by running workers
    inFlight,          \* number of running workers
    closed,            \* pool closed by CancelAndJoin / TurnReclaim
    saved,             \* whether a closing save has completed
    turnInFlight,      \* whether the turn thread has a review in flight
    turnCall,          \* call reviewed by the turn thread (0 when ~turnInFlight)
    turnStarved,       \* true if turn thread hit budget cap while workers held slots
    ranWithStaleClear  \* true if a call executed using a stale captured clear

vars == <<slot, capturedEpoch, currentEpoch, unavailable, reserved, inFlight, closed, saved, turnInFlight, turnCall, turnStarved, ranWithStaleClear>>

TypeOK ==
    /\ Design \in Designs
    /\ slot \in [Calls -> SlotStates]
    /\ capturedEpoch \in [Calls -> Epochs]
    /\ currentEpoch \in Epochs
    /\ unavailable \in Nat
    /\ reserved \in Nat
    /\ inFlight \in Nat
    /\ closed \in BOOLEAN
    /\ saved \in BOOLEAN
    /\ turnInFlight \in BOOLEAN
    /\ turnCall \in Calls \cup {0}
    /\ (~turnInFlight => turnCall = 0)
    /\ turnStarved \in BOOLEAN
    /\ ranWithStaleClear \in BOOLEAN
    /\ inFlight = Cardinality({c \in Calls : slot[c] = "running"})

Init ==
    /\ slot = [c \in Calls |-> "queued"]
    /\ capturedEpoch = [c \in Calls |-> 1]
    /\ currentEpoch = 1
    /\ unavailable = 0
    /\ reserved = 0
    /\ inFlight = 0
    /\ closed = FALSE
    /\ saved = FALSE
    /\ turnInFlight = FALSE
    /\ turnCall = 0
    /\ turnStarved = FALSE
    /\ ranWithStaleClear = FALSE

\* Workers gate on ~closed (not ~saved), so a missing CancelAndJoin before save
\* allows workers to remain in flight or even start across ClosingSave.
Dispatch(c) ==
    /\ ~closed
    /\ slot[c] = "queued"
    /\ inFlight < MaxConcurrent
    /\ IF Design = "no-reserve" THEN
           /\ IF unavailable < MaxTurnReviews THEN
                  /\ slot' = [slot EXCEPT ![c] = "running"]
                  /\ inFlight' = inFlight + 1
              ELSE
                  /\ slot' = [slot EXCEPT ![c] = "skipped"]
                  /\ UNCHANGED inFlight
           /\ UNCHANGED reserved
       ELSE IF unavailable + reserved + 1 < MaxTurnReviews THEN
           /\ slot' = [slot EXCEPT ![c] = "running"]
           /\ reserved' = reserved + 1
           /\ inFlight' = inFlight + 1
       ELSE
           /\ slot' = [slot EXCEPT ![c] = "skipped"]
           /\ UNCHANGED <<reserved, inFlight>>
    /\ UNCHANGED <<capturedEpoch, currentEpoch, unavailable, closed, saved, turnInFlight, turnCall, turnStarved, ranWithStaleClear>>

FinishClear(c) ==
    /\ slot[c] = "running"
    /\ slot' = [slot EXCEPT ![c] = "ready_clear"]
    /\ inFlight' = inFlight - 1
    /\ reserved' = IF Design \in {"no-reserve", "no-release"} THEN reserved ELSE reserved - 1
    /\ UNCHANGED <<capturedEpoch, currentEpoch, unavailable, closed, saved, turnInFlight, turnCall, turnStarved, ranWithStaleClear>>

FinishUnavail(c) ==
    /\ slot[c] = "running"
    /\ slot' = [slot EXCEPT ![c] = "ready_unavail"]
    /\ inFlight' = inFlight - 1
    /\ reserved' = IF Design = "no-reserve" THEN reserved ELSE reserved - 1
    /\ unavailable' = unavailable + 1
    /\ UNCHANGED <<capturedEpoch, currentEpoch, closed, saved, turnInFlight, turnCall, turnStarved, ranWithStaleClear>>

Finish401(c) ==
    /\ slot[c] = "running"
    /\ slot' = [slot EXCEPT ![c] = "ready_401"]
    /\ inFlight' = inFlight - 1
    /\ reserved' = IF Design \in {"no-reserve", "no-release"} THEN reserved ELSE reserved - 1
    /\ UNCHANGED <<capturedEpoch, currentEpoch, unavailable, closed, saved, turnInFlight, turnCall, turnStarved, ranWithStaleClear>>

CancelSlot(c) ==
    /\ ~closed
    /\ slot[c] \in {"queued", "running"}
    /\ slot' = [slot EXCEPT ![c] = "cancelled"]
    /\ IF slot[c] = "running" THEN
           /\ inFlight' = inFlight - 1
           /\ reserved' = IF Design \in {"no-reserve", "no-release"} THEN reserved ELSE reserved - 1
       ELSE
           UNCHANGED <<inFlight, reserved>>
    /\ UNCHANGED <<capturedEpoch, currentEpoch, unavailable, closed, saved, turnInFlight, turnCall, turnStarved, ranWithStaleClear>>

DriftEpoch ==
    /\ ~saved
    /\ currentEpoch = 1
    /\ currentEpoch' = 2
    /\ UNCHANGED <<slot, capturedEpoch, unavailable, reserved, inFlight, closed, saved, turnInFlight, turnCall, turnStarved, ranWithStaleClear>>

ConsumeClear(c) ==
    /\ ~saved
    /\ ~turnInFlight
    /\ slot[c] = "ready_clear"
    /\ IF capturedEpoch[c] = currentEpoch THEN
           /\ slot' = [slot EXCEPT ![c] = "consumed"]
           /\ UNCHANGED ranWithStaleClear
       ELSE IF Design = "stale-clear" THEN
           /\ slot' = [slot EXCEPT ![c] = "consumed"]
           /\ ranWithStaleClear' = TRUE
       ELSE
           /\ slot' = [slot EXCEPT ![c] = "skipped"]
           /\ UNCHANGED ranWithStaleClear
    /\ UNCHANGED <<capturedEpoch, currentEpoch, unavailable, reserved, inFlight, closed, saved, turnInFlight, turnCall, turnStarved>>

\* Non-atomic turn-thread review start (uncaptured, retry after unavailable, 401 replay, or skipped).
\* If unavailable + reserved >= MaxTurnReviews while ~closed and workers hold slots,
\* `design` reclaims the pool (CancelAndJoin); `no-reclaim` records starvation.
TurnStart(c) ==
    /\ ~saved
    /\ ~turnInFlight
    /\ slot[c] \in {"ready_unavail", "ready_401", "skipped"}
    /\ IF unavailable + reserved < MaxTurnReviews THEN
           /\ turnInFlight' = TRUE
           /\ turnCall' = c
           /\ UNCHANGED <<slot, reserved, inFlight, closed, turnStarved>>
       ELSE IF unavailable < MaxTurnReviews /\ ~closed /\ reserved > 0 THEN
           IF Design = "no-reclaim" THEN
               /\ turnStarved' = TRUE
               /\ UNCHANGED <<slot, reserved, inFlight, closed, turnInFlight, turnCall>>
           ELSE
               /\ slot' = [x \in Calls |-> IF slot[x] \in {"queued", "running"} THEN "cancelled" ELSE slot[x]]
               /\ inFlight' = 0
               /\ reserved' = IF Design = "no-release" THEN reserved ELSE 0
               /\ closed' = TRUE
               /\ UNCHANGED <<turnInFlight, turnCall, turnStarved>>
       ELSE FALSE
    /\ UNCHANGED <<capturedEpoch, currentEpoch, unavailable, saved, ranWithStaleClear>>

\* Non-atomic turn-thread review completion: clears or commits one unavailable review.
TurnFinish ==
    /\ turnInFlight
    /\ turnInFlight' = FALSE
    /\ turnCall' = 0
    /\ \/ /\ slot' = [slot EXCEPT ![turnCall] = "consumed"]
          /\ UNCHANGED unavailable
       \/ /\ slot' = [slot EXCEPT ![turnCall] = "ready_unavail"]
          /\ unavailable' = unavailable + 1
    /\ UNCHANGED <<capturedEpoch, currentEpoch, reserved, inFlight, closed, saved, turnStarved, ranWithStaleClear>>

CancelAndJoin ==
    /\ ~saved
    /\ ~closed
    /\ slot' = [c \in Calls |-> IF slot[c] \in {"queued", "running"} THEN "cancelled" ELSE slot[c]]
    /\ inFlight' = 0
    /\ reserved' = IF Design = "no-release" THEN reserved ELSE 0
    /\ closed' = TRUE
    /\ UNCHANGED <<capturedEpoch, currentEpoch, unavailable, saved, turnInFlight, turnCall, turnStarved, ranWithStaleClear>>

ClosingSave ==
    /\ ~saved
    /\ ~turnInFlight
    /\ (Design = "save-while-inflight" \/ closed)
    /\ saved' = TRUE
    /\ UNCHANGED <<slot, capturedEpoch, currentEpoch, unavailable, reserved, inFlight, closed, turnInFlight, turnCall, turnStarved, ranWithStaleClear>>

Next ==
    \/ \E c \in Calls :
        \/ Dispatch(c)
        \/ FinishClear(c)
        \/ FinishUnavail(c)
        \/ Finish401(c)
        \/ CancelSlot(c)
        \/ ConsumeClear(c)
        \/ TurnStart(c)
    \/ TurnFinish
    \/ DriftEpoch
    \/ CancelAndJoin
    \/ ClosingSave

Spec == Init /\ [][Next]_vars

\* At most MaxConcurrent workers run at once.
CapBounded == inFlight <= MaxConcurrent

\* Committed unavailable + reserved worker slots + active turn-thread review <= MaxTurnReviews.
TurnBounded == unavailable + reserved + (IF turnInFlight THEN 1 ELSE 0) <= MaxTurnReviews

\* No worker holds a leaked reservation, and speculative workers never starve a turn-thread review.
TurnThreadSlotReserved ==
    /\ reserved <= inFlight
    /\ (inFlight = 0 => reserved = 0)
    /\ ~turnStarved

\* No call runs using a captured clear after evidence/policy drifted.
NoStaleClear == ~ranWithStaleClear

\* No speculative review worker remains in flight (or can dispatch) once a closing save runs.
NoInFlightAfterSave == saved => (inFlight = 0 /\ closed)

\* Once the pool is closed, an unavailable or skipped call can always be reviewed again
\* whenever committed unavailable reviews are below MaxTurnReviews (no masking latch).
ReviewsAgain ==
    \A c \in Calls :
        (~saved /\ ~turnInFlight /\ closed /\ slot[c] \in {"ready_unavail", "skipped"} /\ unavailable < MaxTurnReviews)
            => unavailable + reserved < MaxTurnReviews

=============================================================================
