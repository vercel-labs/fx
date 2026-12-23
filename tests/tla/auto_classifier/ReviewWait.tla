------------------------------ MODULE ReviewWait ------------------------------
(***************************************************************************)
(* What fx does with one auto-mode action when its safety review cannot   *)
(* reach the reviewer (src/core/permissions/auto_classifier.zig            *)
(* Reviewer.decide, src/core/permissions/review_retry.zig, and             *)
(* src/core/tooling/tool_admission.zig promptUnavailableReview).           *)
(*                                                                         *)
(* A send that fails for a temporary reason (no network, a lost            *)
(* connection, a timeout, a 5xx or a 429) waits and is sent again until    *)
(* the review's budget, two minutes from its first failure, would pass.    *)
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
(* Design "design" is fx now. "hold_child" is fx before it, which asked   *)
(* only a person and held a subagent's action in silence. "today" is fx   *)
(* before both: one retry, a silent hold even with a person present, and  *)
(* no second review of the same action in the turn. Each other Design     *)
(* plants one defect, and the rule check.sh names must catch it.          *)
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

Designs == {"design", "hold_child", "today", "retry_permanent", "retry_refresh",
            "asks_model", "parent_word", "unbounded", "runs_unavailable", "no_review_again"}

\* Who answers the prompts: a person (the terminal, an ACP client), a
\* subagent's parent, or no one (fx ask).
Answerers == {"person", "parent", "none"}

VARIABLES
    answerer,       \* who answers the host's prompts
    phase,
    elapsed,        \* wait units this review spent after its first failure
    sends,          \* sends this review made
    refreshes,      \* credential refreshes this review made
    permanentSeen,  \* this review had a failure that cannot pass by waiting
    reviews,        \* unavailable reviews this turn
    approvedBy,     \* who let the action run
    heldUnreviewed, \* a held action the agent tried again under the turn's budget got no review
    event           \* the last step, for trace checking

vars == <<answerer, phase, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy, heldUnreviewed, event>>

Phases == {"sending", "waiting", "refreshing", "asking", "held", "caution", "ran", "rejected", "cancelled", "done"}

TypeOK ==
    /\ Design \in Designs
    /\ answerer \in Answerers
    /\ phase \in Phases
    /\ elapsed \in Nat
    /\ sends \in Nat
    /\ refreshes \in Nat
    /\ permanentSeen \in BOOLEAN
    /\ reviews \in Nat
    /\ approvedBy \in {"none", "reviewer", "person", "model"}
    /\ heldUnreviewed \in BOOLEAN

Init ==
    /\ answerer \in Answerers
    /\ phase = "sending"
    /\ elapsed = 0
    /\ sends = 1
    /\ refreshes = 0
    /\ permanentSeen = FALSE
    /\ reviews = 0
    /\ approvedBy = "none"
    /\ heldUnreviewed = FALSE
    /\ event = "send"

\* Whether a review with no decision is put to the answerer
\* (tool_admission.zig unavailableReviewAsks).
Asks ==
    CASE Design = "today" -> FALSE
      [] Design = "hold_child" -> answerer = "person"
      [] Design = "asks_model" -> TRUE
      [] OTHER -> answerer \in {"person", "parent"}

\* The review ends with no decision.
Unavailable ==
    /\ reviews' = reviews + 1
    /\ IF Asks
          THEN phase' = "asking" /\ approvedBy' = approvedBy /\ event' = "ask"
       ELSE IF Design = "runs_unavailable"
          THEN phase' = "ran" /\ approvedBy' = "none" /\ event' = "ran"
       ELSE phase' = "held" /\ approvedBy' = approvedBy /\ event' = "held"

Clear ==
    /\ phase = "sending"
    /\ phase' = "ran"
    /\ approvedBy' = "reviewer"
    /\ event' = "clear"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, heldUnreviewed>>

Caution ==
    /\ phase = "sending"
    /\ phase' = "caution"
    /\ event' = "caution"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy, heldUnreviewed>>

\* review_retry.Retry.failed: wait when the wait fits the budget.
WaitFits(w) ==
    IF Design = "today" THEN sends < 2
    ELSE Design = "unbounded" \/ elapsed + w <= Budget

FailTemporary(w) ==
    /\ phase = "sending"
    /\ IF WaitFits(w)
          THEN /\ phase' = "waiting"
               /\ elapsed' = elapsed + w
               /\ event' = "fail_temporary"
               /\ UNCHANGED <<reviews, approvedBy>>
          ELSE /\ Unavailable
               /\ UNCHANGED elapsed
    /\ UNCHANGED <<answerer, sends, refreshes, permanentSeen, heldUnreviewed>>

FailPermanent ==
    /\ phase = "sending"
    /\ permanentSeen' = TRUE
    /\ IF Design = "retry_permanent"
          THEN /\ phase' = "waiting"
               /\ event' = "fail_temporary"
               /\ UNCHANGED <<reviews, approvedBy>>
          ELSE Unavailable
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, heldUnreviewed>>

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
    /\ event' = "refresh"
    /\ UNCHANGED <<answerer, elapsed, sends, permanentSeen, reviews, approvedBy, heldUnreviewed>>

ReplayAfterRefresh ==
    /\ phase = "refreshing"
    /\ phase' = "sending"
    \* retry_classifier.review creates a fresh Retries.init budget.
    /\ elapsed' = 0
    /\ sends' = sends + 1
    /\ event' = "send"
    /\ UNCHANGED <<answerer, refreshes, permanentSeen, reviews, approvedBy, heldUnreviewed>>

\* Replay fails before sending (for example validate_fn or build_fn rejects the
\* refreshed credential).
FailRefresh ==
    /\ phase = "refreshing"
    /\ permanentSeen' = TRUE
    /\ Unavailable
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, heldUnreviewed>>

\* The wait ended: send again.
Wake ==
    /\ phase = "waiting"
    /\ phase' = "sending"
    /\ sends' = sends + 1
    /\ event' = "send"
    /\ UNCHANGED <<answerer, elapsed, refreshes, permanentSeen, reviews, approvedBy, heldUnreviewed>>

\* Esc, through the turn's cancel flag.
Esc ==
    /\ phase \in {"sending", "waiting", "refreshing"}
    /\ phase' = "cancelled"
    /\ event' = "cancelled"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy, heldUnreviewed>>

PersonAllows ==
    /\ phase = "asking"
    /\ answerer # "parent"
    /\ phase' = "ran"
    /\ approvedBy' = IF answerer = "person" THEN "person" ELSE "none"
    /\ event' = "person_allows"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, heldUnreviewed>>

PersonRejects ==
    /\ phase = "asking"
    /\ answerer # "parent"
    /\ phase' = "rejected"
    /\ event' = "person_rejects"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy, heldUnreviewed>>

\* The parent approves: the exact call runs through its own permission check,
\* which a fresh review clears or a person above the parent approves
\* (tool_host.zig answerApproval, tool_runtime.zig checkNestedCall).
ParentAllows ==
    /\ phase = "asking"
    /\ answerer = "parent"
    /\ \E by \in {"reviewer", "person"} :
          approvedBy' = IF Design = "parent_word" THEN "model" ELSE by
    /\ phase' = "ran"
    /\ event' = "parent_allows"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, heldUnreviewed>>

\* The parent refuses, or its own check holds the call.
ParentRefuses ==
    /\ phase = "asking"
    /\ answerer = "parent"
    /\ phase' = "rejected"
    /\ event' = "parent_refuses"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy, heldUnreviewed>>

\* The agent waits, then tries the same held action again
\* (tool_result_errors: "Wait, then try the same action again.").
TryAgain ==
    /\ phase = "held"
    /\ IF reviews < MaxTurnReviews /\ Design \notin {"today", "no_review_again"}
          THEN /\ phase' = "sending"
               /\ elapsed' = 0
               /\ sends' = 1
               /\ refreshes' = 0
               /\ permanentSeen' = FALSE
               /\ event' = "send"
               /\ UNCHANGED <<reviews, heldUnreviewed>>
          ELSE /\ phase' = "held"
               /\ event' = "held"
               /\ heldUnreviewed' = (heldUnreviewed \/ reviews < MaxTurnReviews)
               /\ UNCHANGED <<elapsed, sends, refreshes, permanentSeen, reviews>>
    /\ UNCHANGED <<answerer, approvedBy>>

\* The agent moves on.
GiveUp ==
    /\ phase = "held"
    /\ phase' = "done"
    /\ event' = "done"
    /\ UNCHANGED <<answerer, elapsed, sends, refreshes, permanentSeen, reviews, approvedBy, heldUnreviewed>>

Next ==
    \/ Clear
    \/ Caution
    \/ \E w \in Waits : FailTemporary(w)
    \/ FailPermanent
    \/ StartRefresh
    \/ ReplayAfterRefresh
    \/ FailRefresh
    \/ Wake
    \/ Esc
    \/ PersonAllows
    \/ PersonRejects
    \/ ParentAllows
    \/ ParentRefuses
    \/ TryAgain
    \/ GiveUp

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* An action runs only after a clear or a person's approval (RULES.md R4.2).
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
=============================================================================
