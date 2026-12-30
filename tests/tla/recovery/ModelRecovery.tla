---------------------------- MODULE ModelRecovery ----------------------------
\* Which model choice can answer one waiting request? Recovery.tla owns
\* resend policy. Here a choice can finish after Esc, a retry, or a switch
\* of the team on screen. A tool result belongs to the step that follows it.
\*
\* fx shows the error and opens the wait (ReplyFail) before it reports the
\* failure to the recovery module (ReportFailure), so a choice can claim the
\* wait in between. Such a claim waits in the module's pick flag until the
\* module waits for the person (DeliverClaim).
EXTENDS Naturals
CONSTANTS Bug, MaxWaitGen, MaxSends

Roles == {"root", "instance", "subagent"}
Models == {"m1", "m2", "m3"}
Failures == {"model_not_found", "rejected", "unknown"}
NoPick == [model |-> "none", gen |-> 0]

VARIABLES role, phase, turn, step, toolRuns, reqModel, reqTeam, reqAcct,
          siblingTeam, waitKind, waitGen, pendingPick, sentCount, last,
          reported, consumed, pickFlag

route == <<reqModel, reqTeam, reqAcct>>
work == <<turn, step, toolRuns>>
wait == <<waitKind, waitGen>>
\* reported: the module waits for the person. consumed: the worker's wait
\* took a choice and refuses any other. pickFlag: the choice the module has
\* still to read.
claim == <<reported, consumed, pickFlag>>
vars == <<role, phase, work, route, siblingTeam, wait, pendingPick, sentCount, last, claim>>

Init ==
    /\ role \in Roles
    /\ phase = "idle"
    /\ turn = 1 /\ step = 1 /\ toolRuns = 0
    /\ reqModel = "m1" /\ reqTeam = "A" /\ reqAcct = "X"
    /\ siblingTeam = "A"
    /\ waitKind = "none" /\ waitGen = 0
    /\ pendingPick = NoPick
    /\ sentCount = 0
    /\ last = [current |-> FALSE, different |-> FALSE, reason |-> "none",
               chain |-> 0, sends |-> 0, model |-> "none", chosen |-> "none", early |-> FALSE]
    /\ reported = TRUE /\ consumed = FALSE /\ pickFlag = "none"

StartTurn ==
    /\ phase = "idle"
    /\ phase' = "sending"
    /\ sentCount' = 1
    /\ UNCHANGED <<role, work, route, siblingTeam, wait, pendingPick, last, claim>>

SiblingSwitchesTeam ==
    /\ siblingTeam = "A"
    /\ siblingTeam' = "B"
    /\ UNCHANGED <<role, phase, work, route, wait, pendingPick, sentCount, last, claim>>

ReplyOk ==
    /\ phase = "sending"
    /\ phase' = "done"
    /\ UNCHANGED <<role, work, route, siblingTeam, wait, pendingPick, sentCount, last, claim>>

ReplyToolCall ==
    /\ phase = "sending" /\ step = 1
    /\ phase' = "tool_running"
    /\ UNCHANGED <<role, work, route, siblingTeam, wait, pendingPick, sentCount, last, claim>>

FinishToolAndSend ==
    /\ phase = "tool_running" /\ sentCount < MaxSends
    /\ toolRuns' = toolRuns + 1
    /\ step' = 2
    /\ phase' = "sending"
    /\ sentCount' = sentCount + 1
    /\ UNCHANGED <<role, turn, route, siblingTeam, wait, pendingPick, last, claim>>

\* The error shows and a new wait opens; the module hears of it later.
ReplyFail(kind) ==
    /\ phase = "sending" /\ kind \in Failures /\ waitGen < MaxWaitGen
    /\ phase' = "waiting"
    /\ waitKind' = kind /\ waitGen' = waitGen + 1
    /\ reported' = FALSE /\ consumed' = FALSE /\ pickFlag' = "none"
    /\ UNCHANGED <<role, work, route, siblingTeam, pendingPick, sentCount, last>>

\* The module takes the failure and waits for the person. A choice claimed
\* before this stays in the flag; the planted bug drops it, as a report that
\* treats every earlier answer as stale does.
ReportFailure ==
    /\ phase = "waiting" /\ ~reported
    /\ reported' = TRUE
    /\ pickFlag' = IF Bug = "drops_early_pick" THEN "none" ELSE pickFlag
    /\ UNCHANGED <<role, phase, work, route, siblingTeam, wait, pendingPick, sentCount, last, consumed>>

\* A choice can wait for the catalog before there is even a turn. Its
\* generation is then zero, and it cannot answer a subsequent rejection.
SubmitPick(m) ==
    /\ phase \in {"idle", "waiting"} /\ pendingPick = NoPick
    /\ pendingPick' = [model |-> m, gen |-> waitGen]
    /\ UNCHANGED <<role, phase, work, route, siblingTeam, wait, sentCount, last, claim>>

\* A retry while a pick is pending makes that pick stale, even if the
\* next attempt also fails with model_not_found on the same model.
RetryBeforePick ==
    /\ phase = "waiting" /\ pendingPick # NoPick /\ sentCount < MaxSends
    /\ waitKind # "unknown" /\ ~consumed
    /\ phase' = "sending" /\ sentCount' = sentCount + 1
    /\ UNCHANGED <<role, work, route, siblingTeam, wait, pendingPick, last, claim>>

UserCancel ==
    /\ phase \in {"sending", "waiting"}
    /\ phase' = "cancelled"
    /\ UNCHANGED <<role, work, route, siblingTeam, wait, pendingPick, sentCount, last, claim>>

Current == phase = "waiting" /\ pendingPick.gen = waitGen /\ ~consumed
Different == pendingPick.model \in Models /\ pendingPick.model # reqModel
Continue ==
    /\ (Current \/ Bug = "stale_pick")
    /\ (Different \/ (Bug = "same_model" /\ pendingPick.model = reqModel))
    /\ CASE waitKind = "unknown" -> Bug = "unknown_resends"
         [] role = "subagent" -> Bug # "subagent_blocked"
         [] waitKind = "rejected" -> Bug = "ordinary_resends"
         [] OTHER -> Bug # "current"

\* A root or instance choice for a wait the module has not heard of yet
\* claims it and waits in the flag. Any other choice applies at once.
EarlyClaim == Continue /\ ~reported /\ role # "subagent"

ApplyPick ==
    /\ pendingPick # NoPick /\ sentCount < MaxSends
    /\ pendingPick' = NoPick
    /\ IF EarlyClaim THEN
           /\ consumed' = TRUE /\ pickFlag' = pendingPick.model
           /\ UNCHANGED <<phase, reqModel, sentCount, toolRuns, turn, reqTeam, last, reported>>
       ELSE
           /\ IF Continue THEN
                  /\ phase' = "sending"
                  /\ reqModel' = pendingPick.model
                  /\ sentCount' = sentCount + (IF Bug = "double_send" THEN 2 ELSE 1)
                  /\ toolRuns' = IF Bug = "replays_tool" /\ step = 2 THEN toolRuns + 1 ELSE toolRuns
                  /\ turn' = IF Bug = "new_turn" THEN turn + 1 ELSE turn
                  /\ reqTeam' = IF Bug = "cross_team" THEN siblingTeam ELSE reqTeam
              ELSE UNCHANGED <<phase, reqModel, sentCount, toolRuns, turn, reqTeam>>
           /\ last' = [current |-> Current, different |-> Different, reason |-> waitKind,
                       chain |-> IF Continue /\ step = 2 /\ Current /\ Different /\ waitKind = "model_not_found"
                                 THEN last.chain + 1 ELSE 0,
                       sends |-> sentCount' - sentCount, model |-> reqModel', chosen |-> pendingPick.model,
                       early |-> FALSE]
           /\ UNCHANGED claim
    /\ UNCHANGED <<role, step, reqAcct, siblingTeam, wait>>

\* The waiting module reads a claimed choice and sends on it, once.
DeliverClaim ==
    /\ phase = "waiting" /\ reported /\ pickFlag # "none" /\ sentCount < MaxSends
    /\ phase' = "sending"
    /\ reqModel' = pickFlag
    /\ sentCount' = sentCount + 1
    /\ pickFlag' = "none"
    /\ last' = [current |-> TRUE, different |-> TRUE, reason |-> waitKind,
                chain |-> IF step = 2 /\ waitKind = "model_not_found" THEN last.chain + 1 ELSE 0,
                sends |-> 1, model |-> pickFlag, chosen |-> pickFlag, early |-> TRUE]
    /\ UNCHANGED <<role, work, reqTeam, reqAcct, siblingTeam, wait, pendingPick, reported, consumed>>

Next == StartTurn \/ SiblingSwitchesTeam \/ ReplyOk \/ ReplyToolCall \/ FinishToolAndSend
        \/ (\E k \in Failures : ReplyFail(k)) \/ ReportFailure
        \/ (\E m \in Models \cup {"invalid"} : SubmitPick(m))
        \/ RetryBeforePick \/ ApplyPick \/ DeliverClaim \/ UserCancel
Spec == Init /\ [][Next]_vars

TypeOK == /\ role \in Roles /\ reqModel \in Models /\ waitGen \in 0..MaxWaitGen
          /\ sentCount \in 0..MaxSends /\ step \in 1..2 /\ toolRuns \in 0..1
          /\ phase \in {"idle", "sending", "tool_running", "waiting", "done", "cancelled"}
          /\ reported \in BOOLEAN /\ consumed \in BOOLEAN /\ pickFlag \in Models \cup {"none"}
Continued == last.sends = 1 /\ last.model = last.chosen
ModelPickResumesMissingModel ==
    role # "subagent" /\ last.current /\ last.different /\ last.reason = "model_not_found" => Continued
OrdinaryRejectedWaits == role # "subagent" /\ last.reason = "rejected" => last.sends = 0
UnknownNeverResends == last.reason = "unknown" => last.sends = 0
OnlyDifferentValidModel == ~last.different => last.sends = 0
NoToolReplay == toolRuns = step - 1
NoStaleOrCancelledSend == ~last.current => last.sends = 0
SameAccountAndTeam == reqTeam = "A" /\ reqAcct = "X"
OneSendPerPick == last.sends <= 1
SameTurnNoExtraTurn == turn = 1
SubagentPreserved ==
    role = "subagent" /\ last.current /\ last.different /\ last.reason # "unknown" => Continued
\* A wait the person answered always holds that answer for the module: a
\* claimed wait refuses every other choice and Enter, so a lost claim would
\* leave the request waiting until Esc.
NoStrandedPick == phase = "waiting" /\ reported /\ consumed => pickFlag # "none"
AllSafety == /\ TypeOK /\ ModelPickResumesMissingModel /\ OrdinaryRejectedWaits
             /\ UnknownNeverResends /\ OnlyDifferentValidModel /\ NoToolReplay
             /\ NoStaleOrCancelledSend /\ SameAccountAndTeam /\ OneSendPerPick
             /\ SameTurnNoExtraTurn /\ SubagentPreserved /\ NoStrandedPick

\* The witness must reach a completed root turn after a tool and two picks.
NoFullProgress == ~(role = "root" /\ phase = "done" /\ step = 2 /\ toolRuns = 1
                   /\ waitGen = 2 /\ last.chain = 2 /\ reqModel = "m3" /\ Continued /\ sentCount = 4)
\* The witness must reach a choice claimed before the report that goes out.
NoEarlyClaimSent == ~(role = "root" /\ phase = "done" /\ last.early /\ last.chosen = "m2" /\ Continued
                      /\ waitGen = 1 /\ sentCount = 2)
=============================================================================
