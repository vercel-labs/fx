---------------------------- MODULE CompactionHold ----------------------------
(***************************************************************************)
(* One turn's requests and the compactions between them, as fx decides at  *)
(* each request whether to compact (`window.Headway` in                    *)
(* src/core/compactor/window.zig, fed by the step loop in                  *)
(* src/core/agent/runtime/orchestrator.zig).                               *)
(*                                                                         *)
(* Each step of the turn grows the request by zero or one unit. At each    *)
(* request fx sends it, compacts first, holds compaction and sends it, or  *)
(* stops the turn. A compaction may halve the request, take one unit off   *)
(* it (about what one step adds), leave it as it was, or leave it one unit *)
(* larger, as a compacted text that outgrew its room does. The request     *)
(* rebuilt right after a compaction is always sent as it is. The provider  *)
(* refuses a request over the usable size, and may refuse one from the     *)
(* compaction point on, since it can count more tokens than fx's estimate; *)
(* a refusal leaves an overflow recovery pending. A person may ask for     *)
(* /compact and a resumed session may need a refold of kept reasoning at   *)
(* any request; both stay pending until a compaction runs.                 *)
(*                                                                         *)
(* An automatic compaction made no progress when the request after it is   *)
(* at 90% or more of the last request sent before it (after * 10 >=       *)
(* before * 9), or of the request it compacted when none was sent yet: a   *)
(* compaction that removes only what the newest step added leaves the      *)
(* turn where it was.                                                      *)
(* After one, fx holds automatic compaction until the request has grown by *)
(* Regrowth units, and after MaxNoProgress of them in the turn it stops    *)
(* the turn at the next automatic compaction due.                          *)
(*                                                                         *)
(* What must hold:                                                         *)
(*   NoCompactionLoop   an automatic compaction never starts while the     *)
(*                      request has grown by less than Regrowth since an   *)
(*                      automatic compaction that made no progress, unless *)
(*                      the request cannot be sent                         *)
(*   BoundedNoProgress  a turn runs at most MaxNoProgress automatic        *)
(*                      compactions that make no progress                  *)
(*   ForcedRuns         an overflow recovery, a manual /compact and a      *)
(*                      refold are never held or stopped: the compaction   *)
(*                      runs at that request                               *)
(*   StopOnlyAtCap      the turn stops only after MaxNoProgress automatic  *)
(*                      compactions that made no progress                  *)
(*                                                                         *)
(* Mode selects fx's decision. "guard" is the design. "today" is fx before *)
(* it: compaction whenever due. The rest are planted bugs: "holds_manual", *)
(* "holds_overflow" and "holds_refold" let the hold or the stop apply to   *)
(* that forced compaction, "no_cap" never stops, "counts_every" counts    *)
(* every automatic compaction, whether it made progress or not, and        *)
(* "before_compacted" measures progress against the request it compacted  *)
(* even when the turn sent a smaller one before it.                        *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Usable,         \* the largest request the provider takes
    CompactAt,      \* automatic compaction is due from this size
    Regrowth,       \* growth a hold waits for after no progress
    MaxNoProgress,  \* no-progress automatic compactions before a stop
    MaxRequest,     \* bound on the request size, for the checker
    Mode

Modes == {"guard", "today", "holds_manual", "holds_overflow", "holds_refold", "no_cap", "counts_every", "before_compacted"}
ASSUME Mode \in Modes
ASSUME CompactAt <= Usable /\ Usable < MaxRequest /\ Regrowth >= 1 /\ MaxNoProgress >= 1

VARIABLES
    req,            \* size of the next request
    turn,           \* "running", "done", "stopped" (no room), "failed"
    pending,        \* forced compaction waiting: "none", "manual", "overflow", "refold"
    rebuilt,        \* the next request is the one rebuilt after a compaction
    lastSent,       \* size of the last request sent; 0 for none
    \* fx's state (`window.Headway`)
    before,         \* request before the last automatic compaction, 0 once measured
    noProgress,     \* automatic compactions counted as no progress
    holdUntil,      \* hold while the request is below this; 0 for no hold
    \* What happened, for the properties
    ghostBefore,    \* request before the last automatic compaction, until measured
    stuck,          \* automatic compactions that made no progress
    mark,           \* size the request must reach after the last one; 0 for none
    loop,           \* an automatic compaction started below that size
    forcedHeld      \* a forced compaction was held or stopped

vars == <<req, turn, pending, rebuilt, lastSent, before, noProgress, holdUntil, ghostBefore, stuck, mark, loop, forcedHeld>>

Kinds == {"none", "manual", "overflow", "refold"}

TypeOK ==
    /\ req \in 0..MaxRequest
    /\ turn \in {"running", "done", "stopped", "failed"}
    /\ pending \in Kinds
    /\ rebuilt \in BOOLEAN
    /\ lastSent \in 0..MaxRequest
    /\ before \in 0..MaxRequest
    /\ noProgress \in Nat
    /\ holdUntil \in Nat
    /\ ghostBefore \in 0..MaxRequest
    /\ stuck \in Nat
    /\ mark \in Nat
    /\ loop \in BOOLEAN
    /\ forcedHeld \in BOOLEAN

Init ==
    /\ req = 1
    /\ turn = "running"
    /\ pending = "none"
    /\ rebuilt = FALSE
    /\ lastSent = 0
    /\ before = 0
    /\ noProgress = 0
    /\ holdUntil = 0
    /\ ghostBefore = 0
    /\ stuck = 0
    /\ mark = 0
    /\ loop = FALSE
    /\ forcedHeld = FALSE

Due == req >= CompactAt
TooLarge == req > Usable
NoProgress(b, a) == a * 10 >= b * 9

\* A forced compaction the decision may not hold or stop. The planted bugs
\* treat one kind like an automatic compaction.
Bypasses ==
    \/ pending = "manual" /\ Mode # "holds_manual"
    \/ pending = "overflow" /\ Mode # "holds_overflow"
    \/ pending = "refold" /\ Mode # "holds_refold"

\* fx's decision at a request that is not the one rebuilt after a compaction
\* (`Headway.next`).
Decision ==
    IF Mode = "today" THEN (IF pending # "none" \/ Due THEN "compact" ELSE "send")
    ELSE IF Bypasses THEN "compact"
    ELSE IF ~(pending # "none" \/ Due) THEN "send"
    ELSE IF holdUntil > 0 /\ req < holdUntil /\ ~TooLarge THEN "hold"
    ELSE IF Mode # "no_cap" /\ noProgress >= MaxNoProgress THEN "stop"
    ELSE "compact"

\* The request goes to the provider. One that is too large is refused, and
\* so may be one from the compaction point on, since the provider can count
\* more tokens than fx's estimate: either leaves an overflow recovery
\* pending. Otherwise the model takes a step.
Sent ==
    \E refused \in BOOLEAN :
        /\ TooLarge => refused
        /\ refused => Due
        /\ lastSent' = req
        /\ IF refused
           THEN /\ pending' = "overflow"
                /\ UNCHANGED req
           ELSE /\ \E grow \in 0..1 : req' = IF req + grow > MaxRequest THEN req ELSE req + grow
                /\ UNCHANGED pending

\* The request rebuilt after a compaction: fx measures it, then sends it. One
\* that does not fit ends the turn (`no_compactable_context`).
SendRebuilt ==
    /\ turn = "running" /\ rebuilt
    /\ rebuilt' = FALSE
    /\ IF before > 0
       THEN /\ before' = 0
            /\ IF NoProgress(before, req) \/ Mode = "counts_every"
               THEN /\ noProgress' = noProgress + 1
                    /\ holdUntil' = req + Regrowth
               ELSE /\ holdUntil' = 0
                    /\ UNCHANGED noProgress
       ELSE UNCHANGED <<before, noProgress, holdUntil>>
    /\ IF ghostBefore > 0
       THEN /\ ghostBefore' = 0
            /\ IF NoProgress(ghostBefore, req)
               THEN /\ stuck' = stuck + 1
                    /\ mark' = req + Regrowth
               ELSE /\ mark' = 0
                    /\ UNCHANGED stuck
       ELSE UNCHANGED <<ghostBefore, stuck, mark>>
    /\ IF TooLarge
       THEN /\ turn' = "failed"
            /\ UNCHANGED <<req, pending, lastSent>>
       ELSE /\ Sent
            /\ UNCHANGED turn
    /\ UNCHANGED <<loop, forcedHeld>>

\* A request with new context: fx decides.
Request ==
    /\ turn = "running" /\ ~rebuilt
    /\ LET d == Decision IN
       /\ forcedHeld' = (forcedHeld \/ (pending # "none" /\ d \in {"hold", "stop"}))
       /\ CASE d = "compact" ->
                 LET automatic == pending = "none"
                     from == IF lastSent > 0 THEN lastSent ELSE req IN
                 /\ \E after \in {req \div 2, IF req > 0 THEN req - 1 ELSE 0, req, req + 1} : req' = IF after > MaxRequest THEN req ELSE after
                 /\ rebuilt' = TRUE
                 /\ pending' = "none"
                 /\ before' = IF automatic /\ Mode # "today" THEN (IF Mode = "before_compacted" THEN req ELSE from) ELSE before
                 /\ ghostBefore' = IF automatic THEN from ELSE ghostBefore
                 /\ loop' = (loop \/ (automatic /\ mark > 0 /\ req < mark /\ ~TooLarge))
                 /\ UNCHANGED <<turn, lastSent, noProgress, holdUntil, stuck, mark>>
            [] d = "stop" ->
                 /\ turn' = "stopped"
                 /\ UNCHANGED <<req, pending, rebuilt, lastSent, before, noProgress, holdUntil, ghostBefore, stuck, mark, loop>>
            [] OTHER ->
                 \* "send" or "hold": the request goes as it is.
                 /\ Sent
                 /\ UNCHANGED <<turn, rebuilt, before, noProgress, holdUntil, ghostBefore, stuck, mark, loop>>

\* A person asks for /compact, or a resumed session needs a refold, before
\* the next request.
Ask ==
    /\ turn = "running" /\ ~rebuilt /\ pending = "none"
    /\ \E kind \in {"manual", "refold"} : pending' = kind
    /\ UNCHANGED <<req, turn, rebuilt, lastSent, before, noProgress, holdUntil, ghostBefore, stuck, mark, loop, forcedHeld>>

\* The model ends the turn with its answer.
Finish ==
    /\ turn = "running" /\ ~rebuilt /\ pending = "none" /\ ~TooLarge
    /\ turn' = "done"
    /\ UNCHANGED <<req, pending, rebuilt, lastSent, before, noProgress, holdUntil, ghostBefore, stuck, mark, loop, forcedHeld>>

Next == SendRebuilt \/ Request \/ Ask \/ Finish

Spec == Init /\ [][Next]_vars

NoCompactionLoop == ~loop
BoundedNoProgress == stuck <= MaxNoProgress
ForcedRuns == ~forcedHeld
StopOnlyAtCap == turn = "stopped" => stuck >= MaxNoProgress

\* Witnesses, which the design must violate, so the rules above are not met
\* only because nothing happens: the turn does stop, and an overflow
\* recovery does come while compaction is held.
WitnessNeverStops == turn # "stopped"
WitnessNoOverflowWhileHeld == ~(pending = "overflow" /\ holdUntil > 0)
=============================================================================
