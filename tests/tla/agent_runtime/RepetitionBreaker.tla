-------------------------- MODULE RepetitionBreaker --------------------------
(***************************************************************************)
(* Streaming repetition auto-heal and stop policy for one fx turn          *)
(* (src/core/agent/runtime/orchestrator.zig, RULES.md R3.3, R3.7, R7.2).   *)
(*                                                                         *)
(* When a stream aborts with GatewayStreamRepetition, fx discards the      *)
(* partial output, never treats the event as a transport retry or user     *)
(* cancel, keeps max_output_tokens unchanged, and asks the model to        *)
(* continue in smaller steps up to 2 times per turn (never resetting on    *)
(* later tool steps), unless an unrepeatable provider tool already started *)
(* or the turn is reconciling an unresolved uncertain tool call.           *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS MaxRequests, Bug

Evidence == {"none", "local", "read_provider", "unrepeatable_provider"}
Outcomes == {"none", "answered", "stopped_repetition", "unbounded"}

VARIABLES
    phase,                    \* "waiting" or "done"
    heals,                    \* turn-scoped auto-heal count (cap 2)
    requests,                 \* model requests sent so far in this turn
    transport_retries,        \* transport-layer retries triggered by repetition
    max_tokens,               \* 1 = unchanged, 2 = raised
    reconciling,              \* TRUE while reconciling an uncertain tool call
    healed_after_unrepeatable,\* TRUE if auto-heal ran after unrepeatable tool
    healed_while_reconciling, \* TRUE if auto-heal ran while reconciling
    outcome                   \* terminal outcome

vars == <<phase, heals, requests, transport_retries, max_tokens,
          reconciling, healed_after_unrepeatable, healed_while_reconciling,
          outcome>>

TypeOK ==
    /\ phase \in {"waiting", "done"}
    /\ heals \in 0..MaxRequests
    /\ requests \in 1..MaxRequests
    /\ transport_retries \in 0..MaxRequests
    /\ max_tokens \in 1..2
    /\ reconciling \in BOOLEAN
    /\ healed_after_unrepeatable \in BOOLEAN
    /\ healed_while_reconciling \in BOOLEAN
    /\ outcome \in Outcomes

Init ==
    /\ phase = "waiting"
    /\ heals = 0
    /\ requests = 1
    /\ transport_retries = 0
    /\ max_tokens = 1
    /\ reconciling \in BOOLEAN
    /\ healed_after_unrepeatable = FALSE
    /\ healed_while_reconciling = FALSE
    /\ outcome = "none"

Finish(o) ==
    /\ phase' = "done"
    /\ outcome' = o
    /\ UNCHANGED <<heals, requests, transport_retries, max_tokens,
                   reconciling, healed_after_unrepeatable,
                   healed_while_reconciling>>

ReplyOk ==
    /\ phase = "waiting"
    /\ Finish("answered")

\* A normal tool step advances to the next request without resetting `heals`.
ToolStep ==
    /\ phase = "waiting"
    /\ ~reconciling
    /\ requests < MaxRequests
    /\ requests' = requests + 1
    /\ UNCHANGED <<phase, heals, transport_retries, max_tokens,
                   reconciling, healed_after_unrepeatable,
                   healed_while_reconciling, outcome>>

\* Entering uncertain-call reconciliation is monotonic within the turn.
EnterReconcile ==
    /\ phase = "waiting"
    /\ ~reconciling
    /\ requests < MaxRequests
    /\ reconciling' = TRUE
    /\ requests' = requests + 1
    /\ UNCHANGED <<phase, heals, transport_retries, max_tokens,
                   healed_after_unrepeatable, healed_while_reconciling,
                   outcome>>

ReplyRepeat(ev) ==
    /\ phase = "waiting"
    /\ IF Bug = "today" THEN
           Finish("unbounded")
       ELSE IF Bug = "transport_retry" /\ requests < MaxRequests THEN
           /\ transport_retries' = transport_retries + 1
           /\ requests' = requests + 1
           /\ UNCHANGED <<phase, heals, max_tokens, reconciling,
                          healed_after_unrepeatable, healed_while_reconciling,
                          outcome>>
       ELSE
           LET safe == ((ev /= "unrepeatable_provider") \/ Bug = "heal_after_provider_tool")
                       /\ (~reconciling \/ Bug = "heal_while_reconciling")
               under_cap == heals < 2 \/ Bug = "no_cap"
           IN IF safe /\ under_cap /\ requests < MaxRequests THEN
                  /\ heals' = heals + 1
                  /\ requests' = requests + 1
                  /\ max_tokens' = IF Bug = "raise_max_tokens" THEN 2 ELSE max_tokens
                  /\ healed_after_unrepeatable' =
                         (healed_after_unrepeatable \/ (ev = "unrepeatable_provider"))
                  /\ healed_while_reconciling' =
                         (healed_while_reconciling \/ reconciling)
                  /\ UNCHANGED <<phase, transport_retries, reconciling, outcome>>
              ELSE
                  Finish("stopped_repetition")

Next ==
    \/ ReplyOk
    \/ ToolStep
    \/ EnterReconcile
    \/ \E ev \in Evidence : ReplyRepeat(ev)
    \/ (phase = "done" /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

NoUnboundedRepetition == outcome /= "unbounded"
HealsCapped == heals <= 2
NoHealAfterUnrepeatableTool == ~healed_after_unrepeatable
NoHealWhileReconciling == ~healed_while_reconciling
NeverTransportRetry == transport_retries = 0
MaxTokensUnchanged == max_tokens = 1

=============================================================================
