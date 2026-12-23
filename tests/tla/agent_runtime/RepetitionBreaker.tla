-------------------------- MODULE RepetitionBreaker --------------------------
(***************************************************************************)
(* Streaming repetition and 64 MiB stream-cap retry policy for one fx turn *)
(* (src/core/agent/runtime/orchestrator.zig, RULES.md R3.3, R3.7, R7.2).   *)
(*                                                                         *)
(* When a stream aborts with GatewayStreamRepetition or                    *)
(* GatewayStreamTooLarge, fx discards the partial output, never retries at *)
(* the transport layer, keeps max_output_tokens unchanged, and waits       *)
(* through request_recovery with network backoff (no retry-count cap;      *)
(* bounded here only by MaxRequests so TLC terminates). Only the user can  *)
(* end a retrying turn (or a reconciliation tool violation pauses for      *)
(* review when a provider starts a tool despite tool_choice = none).       *)
(* An unrepeatable provider tool locks reconciliation (tools disabled) for *)
(* every later retry until the model replies in text or the user cancels.  *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS MaxRequests, Bug

Causes == {"repetition", "stream_too_large"}
Evidence == {"none", "local", "read_provider", "unrepeatable_provider"}
Outcomes == {
    "none",
    "answered",
    "user_cancelled",
    "paused_tool_violation",
    "stopped_by_cap",
    "stopped_too_large",
    "unbounded"
}

VARIABLES
    phase,                            \* "sending", "waiting", or "done"
    retries,                          \* retries entered after guard aborts
    requests,                         \* model requests sent (TLC bound only)
    backoff_step,                     \* index into 1, 2, 4, 8, 16, 30s table
    transport_retries,                \* transport-layer retries (must stay 0)
    max_tokens,                       \* 1 = unchanged, 2 = raised
    reconciling,                      \* TRUE while reconciling uncertain tool
    tools_enabled,                    \* FALSE while reconciling
    retried_with_tools_after_uncertain,
    retried_after_violation,
    hot_retry,                        \* TRUE if a retry skipped "waiting"
    outcome                           \* terminal outcome

vars == <<phase, retries, requests, backoff_step, transport_retries,
          max_tokens, reconciling, tools_enabled,
          retried_with_tools_after_uncertain, retried_after_violation,
          hot_retry, outcome>>

TypeOK ==
    /\ phase \in {"sending", "waiting", "done"}
    /\ retries \in 0..MaxRequests
    /\ requests \in 1..MaxRequests
    /\ backoff_step \in 0..5
    /\ transport_retries \in 0..MaxRequests
    /\ max_tokens \in 1..2
    /\ reconciling \in BOOLEAN
    /\ tools_enabled \in BOOLEAN
    /\ retried_with_tools_after_uncertain \in BOOLEAN
    /\ retried_after_violation \in BOOLEAN
    /\ hot_retry \in BOOLEAN
    /\ outcome \in Outcomes

Init ==
    /\ phase = "sending"
    /\ retries = 0
    /\ requests = 1
    /\ backoff_step = 0
    /\ transport_retries = 0
    /\ max_tokens = 1
    /\ \E r \in BOOLEAN : reconciling = r /\ tools_enabled = ~r
    /\ retried_with_tools_after_uncertain = FALSE
    /\ retried_after_violation = FALSE
    /\ hot_retry = FALSE
    /\ outcome = "none"

Finish(o) ==
    /\ phase' = "done"
    /\ outcome' = o
    /\ UNCHANGED <<retries, requests, backoff_step, transport_retries,
                   max_tokens, reconciling, tools_enabled,
                   retried_with_tools_after_uncertain, retried_after_violation,
                   hot_retry>>

ReplyOk ==
    /\ phase = "sending"
    /\ Finish("answered")

\* The user can cancel immediately while waiting or during an active request.
UserCancel ==
    /\ phase \in {"sending", "waiting"}
    /\ Finish("user_cancelled")

\* A normal tool step advances to the next request without leaving "sending".
ToolStep ==
    /\ phase = "sending"
    /\ ~reconciling
    /\ requests < MaxRequests
    /\ requests' = requests + 1
    /\ UNCHANGED <<phase, retries, backoff_step, transport_retries,
                   max_tokens, reconciling, tools_enabled,
                   retried_with_tools_after_uncertain, retried_after_violation,
                   hot_retry, outcome>>

\* Entering uncertain-call reconciliation is monotonic and disables tools.
EnterReconcile ==
    /\ phase = "sending"
    /\ ~reconciling
    /\ requests < MaxRequests
    /\ reconciling' = TRUE
    /\ tools_enabled' = FALSE
    /\ requests' = requests + 1
    /\ UNCHANGED <<phase, retries, backoff_step, transport_retries,
                   max_tokens, retried_with_tools_after_uncertain,
                   retried_after_violation, hot_retry, outcome>>

ReplyAbort(cause, ev) ==
    /\ phase = "sending"
    /\ IF Bug = "today" THEN
           Finish("unbounded")
       ELSE IF Bug = "transport_retry" /\ requests < MaxRequests THEN
           /\ transport_retries' = transport_retries + 1
           /\ requests' = requests + 1
           /\ UNCHANGED <<phase, retries, backoff_step, max_tokens,
                          reconciling, tools_enabled,
                          retried_with_tools_after_uncertain,
                          retried_after_violation, hot_retry, outcome>>
       ELSE IF Bug = "stops_on_cap" /\ retries >= 2 THEN
           Finish("stopped_by_cap")
       ELSE IF Bug = "stops_too_large" /\ cause = "stream_too_large" THEN
           Finish("stopped_too_large")
       ELSE
           LET violation == reconciling /\ ev \in {"local", "read_provider", "unrepeatable_provider"}
           IN IF violation /\ Bug /= "retry_after_violation" THEN
                  Finish("paused_tool_violation")
              ELSE
                  /\ retries < MaxRequests
                  /\ LET next_rec == reconciling \/ (ev = "unrepeatable_provider")
                         next_tools == ~(next_rec /\ Bug /= "tools_after_uncertain")
                         next_backoff == IF backoff_step < 5 THEN backoff_step + 1 ELSE 5
                     IN IF Bug = "hot_retry" /\ requests < MaxRequests THEN
                            /\ phase' = "sending"
                            /\ requests' = requests + 1
                            /\ retries' = retries + 1
                            /\ backoff_step' = next_backoff
                            /\ reconciling' = next_rec
                            /\ tools_enabled' = next_tools
                            /\ hot_retry' = TRUE
                            /\ retried_with_tools_after_uncertain' =
                                   (retried_with_tools_after_uncertain \/ (next_rec /\ next_tools))
                            /\ retried_after_violation' =
                                   (retried_after_violation \/ violation)
                            /\ UNCHANGED <<transport_retries, max_tokens, outcome>>
                        ELSE
                            /\ phase' = "waiting"
                            /\ retries' = retries + 1
                            /\ backoff_step' = next_backoff
                            /\ reconciling' = next_rec
                            /\ tools_enabled' = next_tools
                            /\ retried_with_tools_after_uncertain' =
                                   (retried_with_tools_after_uncertain \/ (next_rec /\ next_tools))
                            /\ retried_after_violation' =
                                   (retried_after_violation \/ violation)
                            /\ UNCHANGED <<requests, transport_retries,
                                           max_tokens, hot_retry, outcome>>

WaitElapsed ==
    /\ phase = "waiting"
    /\ requests < MaxRequests
    /\ phase' = "sending"
    /\ requests' = requests + 1
    /\ max_tokens' = IF Bug = "raise_max_tokens" THEN 2 ELSE max_tokens
    /\ UNCHANGED <<retries, backoff_step, transport_retries, reconciling,
                   tools_enabled, retried_with_tools_after_uncertain,
                   retried_after_violation, hot_retry, outcome>>

Next ==
    \/ ReplyOk
    \/ UserCancel
    \/ ToolStep
    \/ EnterReconcile
    \/ \E c \in Causes, ev \in Evidence : ReplyAbort(c, ev)
    \/ WaitElapsed
    \/ (phase = "done" /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

NoUnboundedRepetition == outcome /= "unbounded"
NeverStopsOnRepetitionOrSize == outcome \notin {"stopped_by_cap", "stopped_too_large"}
WaitsBeforeRetry == ~hot_retry
ToolsOffWhileReconciling == reconciling => ~tools_enabled
NoRetryWithToolsAfterUncertain == ~retried_with_tools_after_uncertain
NoRetryAfterToolViolation == ~retried_after_violation
NeverTransportRetry == transport_retries = 0
MaxTokensUnchanged == max_tokens = 1

=============================================================================
