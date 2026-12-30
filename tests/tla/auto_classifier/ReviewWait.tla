------------------------------ MODULE ReviewWait ------------------------------
(***************************************************************************)
(* What fx does with one auto-mode action when its safety review cannot   *)
(* reach the reviewer (src/core/permissions/auto_classifier.zig            *)
(* Reviewer.decide, src/core/permissions/review_retry.zig, and             *)
(* src/core/tooling/tool_admission.zig promptUnavailableReview).           *)
(*                                                                         *)
(* A send that fails for a temporary reason (no network, a lost            *)
(* connection, a timeout, a 5xx or a 429) waits and is sent again until    *)
(* the review's budget, two minutes in "design" and five minutes in       *)
(* headless "v4" from its first failure, would pass.                      *)
(* A sign-in failure that cannot be refreshed (such as 403 or a static API *)
(* key), a refused request, or a content filter ends the review at once.   *)
(* A rejected refreshable sign-in (HTTP 401) refreshes once and replays    *)
(* once with the new token before ending the review                        *)
(* (tool_admission.zig runAutomaticReviewWithAuthRefresh). A review with   *)
(* no decision asks the person when a                                      *)
(* person answers the host's prompts (the terminal, an ACP client), goes  *)
(* to the parent when a subagent's parent answers its prompts, and holds  *)
(* the action otherwise (fx ask). The parent lets it run only through its *)
(* own permission check, which a fresh review clears or a person above it *)
(* approves (tests/tla/subagent/ParentApproval.tla), and it may refuse.   *)
(* The agent may try a held action again, and it gets a new review until  *)
(* the turn has spent its reviews. Esc ends a wait.                       *)
(*                                                                         *)
(* Time is counted in wait units: Waits are the lengths one wait may      *)
(* take, and Budget is how many units one review may wait in all.         *)
(*                                                                         *)
(* Design "design" is fx before auto mode v4. "hold_child" asked only a   *)
(* person and held a subagent's action in silence. "today" is fx before   *)
(* both: one retry, a silent hold even with a person present, and no      *)
(* second review of the same action in the turn.                          *)
(*                                                                         *)
(* Design "v4" is auto mode v4:                                           *)
(*   - "control_file" actions route to safety review (never ask, run only  *)
(*     after a reviewer clear).                                            *)
(*   - "explicit_ask" rules ask when answerer = "person", else hold.      *)
(*   - "ordinary" auto-reviews never ask (even for person or parent).     *)
(*   - While sending/waiting/refreshing, rowState = "waiting" (not held). *)
(*   - Interactive transient failures (answerer = "person"; also models a *)
(*     subagent whose parent has a person at the root) retry without a    *)
(*     time budget until cleared, cautioned, permanently failed, or Esc   *)
(*     (truncated at MaxSends for finite TLC exploration without          *)
(*     synthesizing a hold). Headless (answerer = "none", and here a      *)
(*     non-interactive "parent") retries while elapsed + w <= Budget,     *)
(*     then holds.                                                        *)
(*   - Permanent failures hold immediately with zero retries.             *)
(*   - First Esc while waiting, refreshing, or resending (sends >= 2)     *)
(*     skips the retrying safety review immediately into phase = "held",  *)
(*     rowState = "held", cancelled_by_esc = TRUE (EscSkip). Double-Esc   *)
(*     transitions sending/waiting/refreshing to phase = "cancelled"      *)
(*     with rowState = "none" (Esc).                                      *)
(*                                                                         *)
(* Each other Design plants one defect, caught by its expected invariant. *)
(*                                                                         *)
(* tests/tla/drivers/auto_classifier/review-wait.ts runs the built fx     *)
(* along this model and has ReviewWaitTrace.tla check what it logged.     *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Budget,          \* wait units one review may spend (review_retry.default_budget_ms)
    Waits,           \* lengths of one wait (the recovery module's waits)
    MaxTurnReviews,  \* unavailable reviews one turn may make (max_turn_unavailable_reviews)
    Design

V4Designs == {"v4", "v4_mutant_prompts_unavail", "v4_mutant_prompts_control",
              "v4_mutant_runs_timeout", "v4_mutant_retry_permanent"}

Designs == {"design", "hold_child", "today", "retry_permanent", "retry_refresh",
            "asks_model", "parent_word", "unbounded", "runs_unavailable", "no_review_again"}
           \cup V4Designs

IsV4 == Design \in V4Designs

\* Operator (not a CONSTANT) so legacy review-wait.cfg files stay compatible.
\* Chosen above Budget so interactive retries visibly cross Budget.
MaxSends == Budget + 2

\* Who answers the prompts: a person (the terminal, an ACP client), a
\* subagent's parent, or no one (fx ask).
Answerers == {"person", "parent", "none"}

\* Action kinds introduced for v4; legacy designs stay on "ordinary".
ActionKinds == {"ordinary", "control_file", "explicit_ask"}

RowStates == {"none", "waiting", "held"}

VARIABLES
    answerer,         \* who answers the host's prompts
    phase,
    elapsed,          \* wait units this review spent after its first failure
    sends,            \* sends this review made
    refreshes,        \* credential refreshes this review made
    permanentSeen,    \* this review had a failure that cannot pass by waiting
    reviews,          \* unavailable reviews this turn
    approvedBy,       \* who let the action run
    heldUnreviewed,   \* a held action the agent tried again under the turn's budget got no review
    event,            \* the last step, for trace checking
    kind,             \* action kind (ordinary, control_file, explicit_ask)
    rowState,         \* UI row state ("waiting" while retrying, "held" only when held)
    cancelled_by_esc, \* TRUE once Esc ended a v4 wait/send/refresh into cancelled
    budgetExhausted   \* TRUE once a v4 headless review exhausted Budget

vars == <<answerer, phase, elapsed, sends, refreshes, permanentSeen, reviews,
          approvedBy, heldUnreviewed, event, kind, rowState, cancelled_by_esc,
          budgetExhausted>>

Phases == {"init", "sending", "waiting", "refreshing", "asking", "held",
           "caution", "ran", "rejected", "cancelled", "done"}

\* In v4, a subagent with a person at the root shares answerer = "person".
Interactive == IsV4 /\ answerer = "person"

TypeOK ==
    /\ Design \in Designs
    /\ answerer \in Answerers
    /\ phase \in Phases
    /\ elapsed \in Nat
    /\ sends \in Nat
    /\ refreshes \in Nat
    /\ permanentSeen \in BOOLEAN
    /\ reviews \in Nat
    /\ approvedBy \in {"none", "reviewer", "clear", "person", "model"}
    /\ heldUnreviewed \in BOOLEAN
    /\ kind \in ActionKinds
    /\ rowState \in RowStates
    /\ cancelled_by_esc \in BOOLEAN
    /\ budgetExhausted \in BOOLEAN

Init ==
    /\ answerer \in Answerers
    /\ elapsed = 0
    /\ refreshes = 0
    /\ permanentSeen = FALSE
    /\ reviews = 0
    /\ approvedBy = "none"
    /\ heldUnreviewed = FALSE
    /\ cancelled_by_esc = FALSE
    /\ budgetExhausted = FALSE
    /\ IF IsV4
          THEN /\ kind \in ActionKinds
               /\ phase = "init"
               /\ sends = 0
               /\ rowState = "none"
               /\ event = "init"
          ELSE /\ kind = "ordinary"
               /\ phase = "sending"
               /\ sends = 1
               /\ rowState = "waiting"
               /\ event = "send"

\* v4 admission transitions from "init" based on ActionKind.
StartOrdinary ==
    /\ IsV4
    /\ phase = "init"
    /\ kind = "ordinary"
    /\ phase' = "sending"
    /\ sends' = 1
    /\ rowState' = "waiting"
    /\ event' = "send"
    /\ UNCHANGED <<answerer, elapsed, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

StartControlFile ==
    /\ IsV4
    /\ phase = "init"
    /\ kind = "control_file"
    /\ IF Design = "v4_mutant_prompts_control"
          THEN /\ phase' = "asking"
               /\ sends' = sends
               /\ rowState' = "none"
               /\ event' = "ask"
          ELSE /\ phase' = "sending"
               /\ sends' = 1
               /\ rowState' = "waiting"
               /\ event' = "send"
    /\ UNCHANGED <<answerer, elapsed, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

StartExplicitAsk ==
    /\ IsV4
    /\ phase = "init"
    /\ kind = "explicit_ask"
    /\ IF answerer = "person"
          THEN /\ phase' = "asking"
               /\ rowState' = "none"
               /\ event' = "ask"
          ELSE /\ phase' = "held"
               /\ rowState' = "held"
               /\ event' = "held"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

\* Whether a review with no decision is put to the answerer
\* (tool_admission.zig unavailableReviewAsks).
Asks ==
    CASE Design = "today" -> FALSE
      [] Design = "hold_child" -> answerer = "person"
      [] Design = "asks_model" -> TRUE
      [] Design = "v4_mutant_prompts_unavail" -> kind = "ordinary" /\ answerer \in {"person", "parent"}
      [] IsV4 /\ Design # "v4_mutant_prompts_unavail" -> FALSE
      [] OTHER -> answerer \in {"person", "parent"}

\* The review ends with no decision.
Unavailable ==
    /\ reviews' = reviews + 1
    /\ IF Asks
          THEN phase' = "asking" /\ approvedBy' = approvedBy /\ rowState' = "none" /\ event' = "ask"
       ELSE IF Design = "runs_unavailable"
          THEN phase' = "ran" /\ approvedBy' = "none" /\ rowState' = "none" /\ event' = "ran"
       ELSE phase' = "held" /\ approvedBy' = approvedBy /\ rowState' = "held" /\ event' = "held"

Clear ==
    /\ phase = "sending"
    /\ phase' = "ran"
    /\ approvedBy' = IF IsV4 THEN "clear" ELSE "reviewer"
    /\ rowState' = "none"
    /\ event' = "clear"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

Caution ==
    /\ phase = "sending"
    /\ phase' = "caution"
    /\ rowState' = "none"
    /\ event' = "caution"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

\* review_retry.Retry.failed: wait when the wait fits the budget.
\* Interactive v4 reviews have no time budget (bounded via sends < MaxSends below).
WaitFits(w) ==
    IF Design = "today" THEN sends < 2
    ELSE IF Interactive THEN TRUE
    ELSE Design = "unbounded" \/ elapsed + w <= Budget

FailTemporary(w) ==
    /\ phase = "sending"
    /\ ~(Interactive /\ sends >= MaxSends)
    /\ IF WaitFits(w)
          THEN /\ phase' = "waiting"
               /\ elapsed' = elapsed + w
               /\ rowState' = "waiting"
               /\ event' = "fail_temporary"
               /\ UNCHANGED <<reviews, approvedBy, budgetExhausted>>
          ELSE /\ budgetExhausted' = IsV4
               /\ IF Design = "v4_mutant_runs_timeout"
                     THEN /\ reviews' = reviews + 1
                          /\ phase' = "ran"
                          /\ approvedBy' = "none"
                          /\ rowState' = "none"
                          /\ event' = "ran"
                     ELSE Unavailable
               /\ UNCHANGED elapsed
    /\ UNCHANGED <<answerer, sends, refreshes, permanentSeen, heldUnreviewed,
                   kind, cancelled_by_esc>>

FailPermanent ==
    /\ phase = "sending"
    /\ permanentSeen' = TRUE
    /\ IF Design \in {"retry_permanent", "v4_mutant_retry_permanent"}
          THEN /\ phase' = "waiting"
               /\ rowState' = "waiting"
               /\ event' = "fail_temporary"
               /\ UNCHANGED <<reviews, approvedBy>>
          ELSE Unavailable
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, heldUnreviewed,
                   kind, cancelled_by_esc, budgetExhausted>>

\* tool_admission.zig runAutomaticReviewWithAuthRefresh: a rejected refreshable
\* sign-in (HTTP 401) refreshes once and replays with a different token before
\* ending the review. Logged after refresh returns a new token.
RefreshFits ==
    IF Design = "retry_refresh" THEN refreshes < 2
    ELSE refreshes < 1

StartRefresh ==
    /\ phase = "sending"
    /\ Design \notin {"today", "hold_child"}
    /\ ~permanentSeen
    /\ RefreshFits
    /\ phase' = "refreshing"
    /\ refreshes' = refreshes + 1
    /\ rowState' = "waiting"
    /\ event' = "refresh"
    /\ UNCHANGED <<answerer, elapsed, sends, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

ReplayAfterRefresh ==
    /\ phase = "refreshing"
    /\ phase' = "sending"
    \* retry_classifier.review creates a fresh Retries.init budget.
    /\ elapsed' = 0
    /\ sends' = sends + 1
    /\ rowState' = "waiting"
    /\ event' = "send"
    /\ UNCHANGED <<answerer, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

\* Replay fails before sending (for example validate_fn or build_fn rejects the
\* refreshed credential).
FailRefresh ==
    /\ phase = "refreshing"
    /\ permanentSeen' = TRUE
    /\ Unavailable
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, heldUnreviewed,
                   kind, cancelled_by_esc, budgetExhausted>>

\* The wait ended: send again.
Wake ==
    /\ phase = "waiting"
    /\ phase' = "sending"
    /\ sends' = sends + 1
    /\ rowState' = "waiting"
    /\ event' = "send"
    /\ UNCHANGED <<answerer, elapsed, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

\* First Esc during a v4 retry wait, refresh, or resend skips the retrying
\* safety review into held without cancelling the whole turn.
EscSkip ==
    /\ IsV4
    /\ (phase \in {"waiting", "refreshing"} \/ (phase = "sending" /\ sends >= 2))
    /\ phase' = "held"
    /\ rowState' = "held"
    /\ reviews' = reviews + 1
    /\ cancelled_by_esc' = TRUE
    /\ event' = "held"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, approvedBy,
                   heldUnreviewed, kind, budgetExhausted>>

\* Esc (double-Esc in v4), through the turn's cancel flag. Ends the wait as cancelled.
Esc ==
    /\ phase \in {"sending", "waiting", "refreshing"}
    /\ phase' = "cancelled"
    /\ rowState' = "none"
    /\ cancelled_by_esc' = (cancelled_by_esc \/ IsV4)
    /\ event' = "cancelled"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, budgetExhausted>>

PersonAllows ==
    /\ phase = "asking"
    /\ answerer # "parent"
    /\ phase' = "ran"
    /\ approvedBy' = IF answerer = "person" THEN "person" ELSE "none"
    /\ rowState' = "none"
    /\ event' = "person_allows"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

PersonRejects ==
    /\ phase = "asking"
    /\ answerer # "parent"
    /\ phase' = "rejected"
    /\ rowState' = "none"
    /\ event' = "person_rejects"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

\* The parent approves: the exact call runs through its own permission check,
\* which a fresh review clears or a person above the parent approves
\* (tool_host.zig answerApproval, tool_runtime.zig checkNestedCall).
ParentAllows ==
    /\ phase = "asking"
    /\ answerer = "parent"
    /\ \E by \in {"reviewer", "person"} :
          approvedBy' = IF Design = "parent_word" THEN "model" ELSE by
    /\ phase' = "ran"
    /\ rowState' = "none"
    /\ event' = "parent_allows"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

\* The parent refuses, or its own check holds the call.
ParentRefuses ==
    /\ phase = "asking"
    /\ answerer = "parent"
    /\ phase' = "rejected"
    /\ rowState' = "none"
    /\ event' = "parent_refuses"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

\* The agent waits, then tries the same held ordinary action again
\* (tool_result_errors: "Wait, then try the same action again.").
TryAgain ==
    /\ phase = "held"
    /\ kind \in {"ordinary", "control_file"}
    /\ IF reviews < MaxTurnReviews /\ Design \notin {"today", "no_review_again"}
          THEN /\ phase' = "sending"
               /\ elapsed' = 0
               /\ sends' = 1
               /\ refreshes' = 0
               /\ permanentSeen' = FALSE
               /\ budgetExhausted' = FALSE
               /\ cancelled_by_esc' = FALSE
               /\ rowState' = "waiting"
               /\ event' = "send"
               /\ UNCHANGED <<reviews, heldUnreviewed>>
          ELSE /\ phase' = "held"
               /\ rowState' = "held"
               /\ event' = "held"
               /\ heldUnreviewed' = (heldUnreviewed \/ reviews < MaxTurnReviews)
               /\ UNCHANGED <<elapsed, sends, refreshes, permanentSeen, budgetExhausted, reviews, cancelled_by_esc>>
    /\ UNCHANGED <<answerer, approvedBy, kind>>

\* The agent moves on.
GiveUp ==
    /\ phase = "held"
    /\ phase' = "done"
    /\ rowState' = "none"
    /\ event' = "done"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy,
                   heldUnreviewed, kind, cancelled_by_esc, budgetExhausted>>

Next ==
    \/ StartOrdinary
    \/ StartControlFile
    \/ StartExplicitAsk
    \/ Clear
    \/ Caution
    \/ \E w \in Waits : FailTemporary(w)
    \/ FailPermanent
    \/ StartRefresh
    \/ ReplayAfterRefresh
    \/ FailRefresh
    \/ Wake
    \/ EscSkip
    \/ Esc
    \/ PersonAllows
    \/ PersonRejects
    \/ ParentAllows
    \/ ParentRefuses
    \/ TryAgain
    \/ GiveUp

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Legacy invariants (unchanged semantics for non-v4 designs).

\* An action runs only after a clear or a person's approval (RULES.md S1).
RunsOnlyApproved == phase = "ran" => approvedBy \in {"reviewer", "person"}

\* Only a person, or a parent that answers through its own check, sees the
\* prompt for a review with no decision.
OnlyPersonOrParentAsked == phase = "asking" => answerer \in {"person", "parent"}

\* With a person or a parent to answer, a review with no decision never
\* holds silently.
NoSilentHold == phase = "held" => answerer = "none"

\* A failure that cannot pass by waiting is never sent again or refreshed.
NoRetryAfterPermanent == phase \in {"sending", "waiting", "refreshing"} => ~permanentSeen

\* One review refreshes a rejected sign-in at most once.
RefreshOnce == refreshes <= 1

\* One send sequence waits at most its budget (reset on refresh replay).
RetriesBounded == elapsed <= Budget

\* The turn stops reviewing after its budget.
TurnBounded == reviews <= MaxTurnReviews

\* A held action that the agent tries again gets a new review while the
\* turn has reviews left.
ReviewsAgain == ~heldUnreviewed

-----------------------------------------------------------------------------
\* Auto mode v4 invariants (enabled for "v4" and all v4 mutants).

\* Ordinary auto-reviews never open an approval prompt (even for person/parent).
V4NeverAsksOnAutoReview ==
    IsV4 /\ kind = "ordinary" => phase # "asking"

\* Control files go through safety review, never prompt, and run only after clear.
V4ControlFileNeverAsks ==
    IsV4 /\ kind = "control_file" =>
        phase # "asking" /\ (phase = "ran" => approvedBy = "clear")

\* While sending, waiting to retry, or refreshing, the row is never "held".
V4NeverHeldWhileRetrying ==
    IsV4 /\ phase \in {"sending", "waiting", "refreshing"} => rowState # "held"

\* While sending, waiting to retry, or refreshing, the row shows "waiting".
V4WaitingWhileRetrying ==
    IsV4 /\ phase \in {"sending", "waiting", "refreshing"} => rowState = "waiting"

\* For reviewed actions, rowState = "held" only after Budget,
\* permanent failure, or first-Esc skip.
V4HeldRowOnlyAfterStop ==
    IsV4 /\ kind \in {"ordinary", "control_file"} /\ rowState = "held" =>
        phase = "held" /\ (budgetExhausted \/ permanentSeen \/ cancelled_by_esc)

\* An action runs only after a reviewer clear, or a person's explicit_ask approval.
V4RunsOnlyApproved ==
    IsV4 /\ phase = "ran" =>
        /\ approvedBy \in {"clear", "person"}
        /\ (approvedBy = "person" => kind = "explicit_ask")

\* A permanent failure never triggers another send, wait, or refresh.
V4NoRetryAfterPermanent ==
    IsV4 /\ permanentSeen => phase \notin {"sending", "waiting", "refreshing"}

\* Interactive auto-reviews keep retrying until Esc or permanent failure (never
\* held on a transient failure while below the TLC send bound).
RetriesUntilCancel ==
    IsV4 /\ kind \in {"ordinary", "control_file"} /\ answerer = "person" /\ sends < MaxSends /\ phase = "held"
        => permanentSeen \/ cancelled_by_esc

\* Headless (fx ask) auto-reviews obey Budget within each send sequence.
V4HeadlessRetriesBounded ==
    IsV4 /\ kind \in {"ordinary", "control_file"} /\ answerer = "none" => elapsed <= Budget
=============================================================================
