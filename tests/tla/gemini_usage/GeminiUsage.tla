----------------------------- MODULE GeminiUsage -----------------------------
(***************************************************************************)
(* What fx records and shows for Google Gemini usage: only what Google     *)
(* itself reports.                                                         *)
(*                                                                         *)
(* Code: the usage reducer in src/gateway/gemini_interactions_protocol.zig *)
(* (a reply's token counts, never a price), `Ledger.record` in             *)
(* src/core/session_usage/session_usage.zig (a plan's request never keeps  *)
(* an amount), `tierEvidence` in src/gateway/gemini_errors.zig (what a     *)
(* 429's quota ids say about a key's tier), `recordKeyTier` in             *)
(* src/gateway/google_gemini.zig with src/core/auth/gemini_key_tier.zig    *)
(* (the process's free-tier mark), and `SignIns.connections` in            *)
(* src/core/app/usage_host.zig (what `/usage` shows for a Gemini key).     *)
(*                                                                         *)
(* Google sends a Gemini reply's token counts and no price, for an API key *)
(* and for a Google AI Ultra plan alike, and no endpoint an API key can    *)
(* call names its tier or cost. Only a 429 says something: its quota ids   *)
(* end in `FreeTier` when the key's project is on the free tier, and name  *)
(* other quotas when it is not. A 429 can also name no quota at all.       *)
(*                                                                         *)
(* The person uses one of two API keys or the plan, and can switch at any  *)
(* time. Google can move a key between tiers (billing linked or removed).  *)
(* A plan reply's price input stands for a defect upstream that hands the  *)
(* record an amount for a plan request; the record must still keep none.   *)
(* fx can restart, and the session's saved requests come back.             *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Keys,           \* the Gemini API keys the person can use
    MaxRequests,    \* replies one session records
    Experiment,     \* whether experimental.provider_usage is on
    Design,         \* "a": a process mark tied to the key; "b": a mark saved on the session's row
    Bug             \* "none", or one planted defect (see the actions)

Plan == "plan"
Credentials == Keys \cup {Plan}
Evidence == {"free_tier", "not_free", "none"}
Tokens == {0, 3}
Amount == 7

Price(kind, amount) == [kind |-> kind, amount |-> amount]
NoPrice == Price("unavailable", 0)

\* What a 429 can say about a key on each tier: its quota ids end in
\* `FreeTier` on the free tier and name other quotas on a paid tier; any
\* 429 can name no quota.
EvidenceFor(t) == IF t = "free" THEN {"free_tier", "none"} ELSE {"not_free", "none"}

VARIABLES
    cred,       \* the credential in use
    tier,       \* each key's tier at Google
    mark,       \* design a: the process's mark, [key, free]
    rowFree,    \* design b: the mark saved on the session's Google key row
    reqs,       \* the session's recorded requests: [cred, tokens, price, input]
    first,      \* each recorded request's price when it was recorded
    sent,       \* tokens Google reported, summed over recorded replies
    lastEv,     \* each key's last tier evidence from Google, ever
    lastRun     \* the newest tier evidence of this run: [key, ev], or none

vars == <<cred, tier, mark, rowFree, reqs, first, sent, lastEv, lastRun>>

NoMark == [key |-> "none", free |-> FALSE]
NoRun == [key |-> "none", ev |-> "none"]

Init ==
    \* One start: Switch and ChangeTier reach every other credential and tier.
    /\ cred = CHOOSE k \in Keys : TRUE
    /\ tier = [k \in Keys |-> "free"]
    /\ mark = NoMark
    /\ rowFree = FALSE
    /\ reqs = <<>>
    /\ first = <<>>
    /\ sent = 0
    /\ lastEv = [k \in Keys |-> "none"]
    /\ lastRun = NoRun

(***************************************************************************)
(* What the record keeps as a reply's price. Google reports none for a key *)
(* reply; a plan's request never keeps an amount (`Ledger.record`).        *)
(***************************************************************************)
Kept(c, input) ==
    IF c \in Keys THEN
        (IF Bug = "key-estimate" THEN Price("estimated", Amount) ELSE NoPrice)
    ELSE IF input = "amount" /\ Bug = "no-plan-guard" THEN Price("reported", Amount)
    ELSE NoPrice

Switch(c) ==
    /\ c # cred
    /\ cred' = c
    /\ UNCHANGED <<tier, mark, rowFree, reqs, first, sent, lastEv, lastRun>>

\* Google moves a key between tiers. Nothing tells fx.
ChangeTier(k) ==
    /\ tier' = [tier EXCEPT ![k] = IF @ = "free" THEN "paid" ELSE "free"]
    /\ UNCHANGED <<cred, mark, rowFree, reqs, first, sent, lastEv, lastRun>>

\* A reply on the credential in use, with Google's token count. A plan
\* reply's `input` is an amount handed to the record by mistake, or none.
Reply(t, input) ==
    /\ Len(reqs) < MaxRequests
    /\ input = "amount" => cred = Plan
    /\ LET p == Kept(cred, input)
           kept == IF Bug = "skip-unpriced" /\ p.kind = "unavailable" THEN 0 ELSE t
       IN /\ reqs' = Append(reqs, [cred |-> cred, tokens |-> kept, price |-> p, input |-> input])
          /\ first' = Append(first, p)
    /\ sent' = sent + t
    /\ UNCHANGED <<cred, tier, mark, rowFree, lastEv, lastRun>>

\* The process's mark after a key's 429 (`gemini_key_tier.next`). Only the
\* key's own evidence counts; a 429 that names no quota changes nothing.
NextMark(k, ev) ==
    CASE Bug = "any-429" /\ ev # "free_tier" -> [key |-> k, free |-> TRUE]
      [] ev = "free_tier" -> [key |-> k, free |-> TRUE]
      [] ev = "not_free" /\ Bug # "stale-paid" -> [key |-> k, free |-> FALSE]
      [] OTHER -> mark

\* A 429 on the credential in use. On the plan route its quota ids can name
\* anything, and fx notes nothing.
Refused(ev) ==
    /\ cred \in Keys => ev \in EvidenceFor(tier[cred])
    /\ LET noted == cred \in Keys /\ (Experiment \/ Bug = "no-gate") /\ Bug # "current"
       IN /\ mark' = IF noted /\ Design = "a" THEN NextMark(cred, ev) ELSE mark
          /\ rowFree' = IF noted /\ Design = "b" /\ ev # "none" THEN ev = "free_tier" ELSE rowFree
    /\ lastEv' = IF cred \in Keys /\ ev # "none" THEN [lastEv EXCEPT ![cred] = ev] ELSE lastEv
    /\ lastRun' = IF cred \in Keys /\ ev # "none" THEN [key |-> cred, ev |-> ev] ELSE lastRun
    /\ UNCHANGED <<cred, tier, reqs, first, sent>>

\* fx restarts and resumes the session: the process's mark is gone, and the
\* saved requests and the saved row mark come back.
Restart ==
    /\ mark' = NoMark
    /\ lastRun' = NoRun
    /\ reqs' = IF Bug = "reprice-on-resume"
                 THEN [i \in 1..Len(reqs) |-> [reqs[i] EXCEPT !.price = IF reqs[i].cred \in Keys THEN Price("estimated", Amount) ELSE @]]
                 ELSE reqs
    /\ UNCHANGED <<cred, tier, rowFree, first, sent, lastEv>>

Next ==
    \/ \E c \in Credentials : Switch(c)
    \/ \E k \in Keys : ChangeTier(k)
    \/ \E t \in Tokens, input \in {"none", "amount"} : Reply(t, input)
    \/ \E ev \in Evidence : Refused(ev)
    \/ Restart

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* What `/usage` shows for the credential in use: the free-tier label.
Label ==
    /\ cred \in Keys
    /\ IF Design = "a"
         THEN (Bug = "unkeyed" /\ mark.free) \/ (mark.key = cred /\ mark.free)
         ELSE rowFree

HasAmount(p) == p.kind \in {"reported", "estimated", "partial"}

RECURSIVE TokenSum(_)
TokenSum(s) == IF s = <<>> THEN 0 ELSE Head(s).tokens + TokenSum(Tail(s))

TypeOK ==
    /\ cred \in Credentials
    /\ tier \in [Keys -> {"free", "paid"}]
    /\ mark \in [key: Keys \cup {"none"}, free: BOOLEAN]
    /\ rowFree \in BOOLEAN
    /\ Len(reqs) <= MaxRequests
    /\ Len(first) = Len(reqs)
    /\ lastEv \in [Keys -> Evidence]

\* A Gemini API key's request keeps its tokens and never a cost.
KeyNeverPriced == \A i \in 1..Len(reqs) : reqs[i].cred \in Keys => ~HasAmount(reqs[i].price)

\* A Google AI Ultra plan's request never keeps a dollar amount.
PlanNeverPriced == \A i \in 1..Len(reqs) : reqs[i].cred = Plan => ~HasAmount(reqs[i].price)

\* Every token Google reported is in the record.
TokensKept == TokenSum(reqs) = sent

\* A saved request's price never changes: no resume or newer fx reprices it.
NoReprice == \A i \in 1..Len(reqs) : reqs[i].price = first[i]

\* The label shows only what Google last said about the key in use.
LabelFromGoogle == Label => lastEv[cred] = "free_tier"

\* The label is dark while experimental.provider_usage is off.
LabelNeedsExperiment == Label => Experiment

\* When Google's newest tier evidence in this run is free tier for the key
\* in use, the label shows.
LabelUsed ==
    (Experiment /\ cred \in Keys /\ lastRun = [key |-> cred, ev |-> "free_tier"]) => Label
=============================================================================
