---------------------------- MODULE HookRun ----------------------------
(* The code for hooks v2 is not landed yet. This model is written before the
   code, from its spec and tests/tla/drivers/hooks/sequences.md.

   One run of one hook event, with up to three hooks in the hook file. The
   actors are fx, up to three hook processes, a person who may cancel while
   hooks run (or after the result, before fx acts), and an editor who may
   change a hook's hash in its file at any time. Event is PreToolUse (the
   denying event) or Notification (no result and no act, and the question
   does not wait for the hook).

   The steps are the steps of sequences.md, with those names as actions:
     Fire      the event happens
     Match     fx chooses the hooks that fit the event (any subset, or none)
     Trust     fx checks approval of a hook right before its start
     Start     fx starts one hook process
     Exit      a hook process ends (exit, timeout, or stopped by a cancel)
     Answer    fx records what one hook said
     Result    fx combines the answers of the run (only if some hook answered)
     Act       fx does what the result says (block, allow, ask, or none)
     Question  for Notification, fx shows the question (does not wait for exit)
   Cancel (the person) and Edit (the editor) are the other actions.

   The model includes:
   - hooks running at the same time, with a limit (MaxConcurrent, 2 here);
   - a hook timeout (a hung hook exits as timeout through fx's deadline);
   - a broken hook with if_broken block (hooks 1 and 3) and if_broken continue
     (hook 2);
   - a changed hook (the editor changes an approved hook's hash) and a new hook
     (a hook in NewHooks, never approved);
   - a cancel while hooks run, and a cancel after the result;
   - a hook that denies and leaves a child holding stdout open: the result is
     final when the hook process exits, and fx then stops its process group;
   - the check directly before each start: the exact hash that was checked is
     the one started;
   - no hook fits, or every fitting hook is new: Act comes directly, with no
     Result;
   - a stopped hook has exit stopped and no answer.

   Invariants:
     DenyAlwaysBlocks      rule 1: a hook that answers deny blocks the action
     ChangedBlocks         rule 10 / Q5: changed blocks the action
     BrokenBlocks          rule 2 / Q5: a blocking broken hook blocks the action
     NoActBeforeResult     Q4: Act comes after Result when a hook started or
                           answered; a run has at most one Act
     NoResultBeforeAnswers Q3: a result that is not cancelled comes after the
                           answer of every hook that started (and every changed)
     NoResultWithoutAnswer Q5/S07/S08: a run has a Result only if a hook answered
     StoppedHookHasNoAnswer S15: a stopped hook has no answer
     TrustBeforeStart      rule 12 / Q2: Start has a Trust of the same version
                           of that hook directly before it
     NoWorkAfterCancel     rule 8 / Q14: after Cancel, no Start, tool, or model
                           work
     NoProcessLeft         rule 4 / D7: no hook process or child is alive at end
     ConcurrencyBound      rule 6 / Q9: at most MaxConcurrent hooks run at once
     NotificationNoResultOrAct S14: Notification has no Result and no Act
   Property:
     RunnerEnds            every run ends

   Constants select the design or one planted defect:
     Event                 PreToolUse or Notification
     MaxConcurrent         the limit on hooks running at once
     MaxEdits              how many hash changes the editor can make per hook
     NewHooks              hook numbers whose id has never been approved
     BrokenBlocksOn        TRUE: a broken PreToolUse hook blocks unless its
                           if_broken is continue (hook 2)
     DenyWins              FALSE: an allow wins over a deny (rule 1 broken)
     ChangedBlocksOn       FALSE: a changed hook is ignored (rule 10 broken)
     ResultNeedsAnswer     FALSE: a run emits Result none with no answer
     StoppedAnswers        TRUE: a stopped hook gets an answer (S15 broken)
     ActNeedsResult        FALSE: fx can act before Result (Q4 broken)
     WaitAllAnswers        FALSE: Result can come before an exited hook answers
     RequireTrustStep      FALSE: Start can skip Trust (rule 12 broken)
     CheckTrustVersion     FALSE: Start can use a version other than the one it
                           checked (rule 12 broken)
     RespectCancel         FALSE: Start and Act ignore a cancel (rule 8 broken)
     StopGroupOnExit       FALSE: fx leaves a leftover child alive at the end
     ConcurrencyLimitOn    FALSE: Start ignores MaxConcurrent (rule 6 broken)
     TimeoutOn             FALSE: a hung hook never exits (liveness broken)
     NotificationActs      TRUE: Notification emits Result and Act (S14 broken) *)
EXTENDS Naturals, FiniteSets

CONSTANTS Event, MaxConcurrent, MaxEdits, NewHooks, BrokenBlocksOn, DenyWins,
          ChangedBlocksOn, ResultNeedsAnswer, StoppedAnswers, ActNeedsResult,
          WaitAllAnswers, RequireTrustStep, CheckTrustVersion, RespectCancel,
          StopGroupOnExit, ConcurrencyLimitOn, TimeoutOn, NotificationActs

Hooks == 1..3
None == 99

\* Hook 2 has if_broken: continue; hooks 1 and 3 have if_broken: block.
BrokenContinues(h) == h = 2

\* A hook id that was approved has hash version 0. NewHooks have no approval.
Approved(h) == IF h \in NewHooks THEN None ELSE 0

Statuses == {"idle", "pending", "ready", "new", "changed", "running", "hung",
             "exited", "answered", "changedAnswered", "stopped"}
Answers == {"-", "none", "allow", "deny", "broken", "changed"}
Results == {"-", "none", "allow", "deny", "cancelled"}
Acts == {"-", "block", "allow", "ask", "none"}

VARIABLES phase, matched, status, pending, answer, ver, childAlive, result,
          act, cancelled, badStart, afterCancelStart, afterCancelTool,
          afterCancelModel, questioned

vars == <<phase, matched, status, pending, answer, ver, childAlive, result,
          act, cancelled, badStart, afterCancelStart, afterCancelTool,
          afterCancelModel, questioned>>

TypeOK ==
    /\ phase \in {"before", "fired", "run", "result", "done"}
    /\ matched \in SUBSET Hooks
    /\ status \in [Hooks -> Statuses]
    /\ pending \in [Hooks -> Answers]
    /\ answer \in [Hooks -> Answers]
    /\ ver \in [Hooks -> 0..MaxEdits]
    /\ childAlive \in [Hooks -> BOOLEAN]
    /\ result \in Results
    /\ act \in Acts
    /\ cancelled \in BOOLEAN
    /\ badStart \in BOOLEAN
    /\ afterCancelStart \in BOOLEAN
    /\ afterCancelTool \in BOOLEAN
    /\ afterCancelModel \in BOOLEAN
    /\ questioned \in BOOLEAN

RunningCount == Cardinality({h \in Hooks : status[h] \in {"running", "hung"}})

Stopped == RespectCancel /\ cancelled

AnyStartedOrAnswered ==
    \E h \in Hooks :
        status[h] \in {"running", "hung", "exited", "answered", "stopped"}
        \/ answer[h] # "-"

Init ==
    /\ phase = "before"
    /\ matched = {}
    /\ status = [h \in Hooks |-> "idle"]
    /\ pending = [h \in Hooks |-> "-"]
    /\ answer = [h \in Hooks |-> "-"]
    /\ ver = [h \in Hooks |-> 0]
    /\ childAlive = [h \in Hooks |-> FALSE]
    /\ result = "-"
    /\ act = "-"
    /\ cancelled = FALSE
    /\ badStart = FALSE
    /\ afterCancelStart = FALSE
    /\ afterCancelTool = FALSE
    /\ afterCancelModel = FALSE
    /\ questioned = FALSE

\* The event fires. The hooks that fit it are chosen in Match.
Fire ==
    /\ phase = "before"
    /\ phase' = "fired"
    /\ UNCHANGED <<matched, status, pending, answer, ver, childAlive, result,
                   act, cancelled, badStart, afterCancelStart, afterCancelTool,
                   afterCancelModel, questioned>>

\* Choose the hooks that fit this event; the set may be empty.
Match ==
    /\ phase = "fired"
    /\ \E m \in SUBSET Hooks :
         /\ matched' = m
         /\ status' = [h \in Hooks |-> IF h \in m THEN "pending" ELSE "idle"]
         /\ phase' = "run"
    /\ UNCHANGED <<pending, answer, ver, childAlive, result, act, cancelled,
                   badStart, afterCancelStart, afterCancelTool, afterCancelModel,
                   questioned>>

\* The person cancels while hooks run, or after the result before fx acts.
Cancel ==
    /\ phase \in {"run", "result"}
    /\ ~cancelled
    /\ cancelled' = TRUE
    /\ UNCHANGED <<phase, matched, status, pending, answer, ver, childAlive,
                   result, act, badStart, afterCancelStart, afterCancelTool,
                   afterCancelModel, questioned>>

\* The editor changes the hash of an approved hook in its file.
Edit(h) ==
    /\ phase # "done"
    /\ h \notin NewHooks
    /\ ver[h] < MaxEdits
    /\ ver' = [ver EXCEPT ![h] = @ + 1]
    /\ UNCHANGED <<phase, matched, status, pending, answer, childAlive, result,
                   act, cancelled, badStart, afterCancelStart, afterCancelTool,
                   afterCancelModel, questioned>>

\* The trust check directly before a start.
Trust(h) ==
    /\ phase = "run"
    /\ status[h] = "pending"
    /\ ~Stopped
    /\ status' = [status EXCEPT ![h] =
          IF h \in NewHooks THEN "new"
          ELSE IF ver[h] = Approved(h) THEN "ready"
          ELSE "changed"]
    /\ pending' = IF h \notin NewHooks /\ ver[h] # Approved(h)
                    THEN [pending EXCEPT ![h] = "changed"]
                    ELSE pending
    /\ UNCHANGED <<phase, matched, answer, ver, childAlive, result, act,
                   cancelled, badStart, afterCancelStart, afterCancelTool,
                   afterCancelModel, questioned>>

\* The version Start actually starts: the one the Trust step checked when
\* CheckTrustVersion is true, or the file's current version otherwise.
StartedVersion(h) == IF CheckTrustVersion THEN Approved(h) ELSE ver[h]

\* Which hooks Start may start under the chosen constants.
StartAllowed(h) ==
    /\ ( \/ /\ RequireTrustStep /\ status[h] = "ready" /\ h \notin NewHooks
          \/ /\ ~RequireTrustStep /\ status[h] \in {"pending", "ready"} )
    /\ ~Stopped
    /\ (ConcurrencyLimitOn => (RunningCount < MaxConcurrent))

\* Start one hook. A hook may run normally or hang; a hung hook is killed by
\* the timeout when TimeoutOn is true.
Start(h) ==
    /\ phase = "run"
    /\ status[h] \in {"pending", "ready"}
    /\ StartAllowed(h)
    /\ \E s \in {"running", "hung"} : status' = [status EXCEPT ![h] = s]
    /\ badStart' = (badStart \/
          ~(status[h] = "ready" /\ h \notin NewHooks
            /\ StartedVersion(h) = Approved(h)))
    /\ afterCancelStart' = (afterCancelStart \/ cancelled)
    /\ UNCHANGED <<phase, matched, pending, answer, ver, childAlive, result,
                   act, cancelled, afterCancelStart,
                   afterCancelTool, afterCancelModel, questioned>>

OutValue(o) ==
    IF o = "leftover" THEN "deny"
    ELSE IF o = "timeout" THEN "broken"
    ELSE o

ExitOutcomes(h) ==
    IF status[h] = "hung"
       THEN (IF TimeoutOn THEN {"timeout"} ELSE {})
       ELSE IF Event = "Notification"
         THEN {o \in {"none", "broken", "timeout"} : o # "timeout" \/ TimeoutOn}
         ELSE {o \in {"deny", "allow", "none", "broken", "leftover", "timeout"} :
                   o # "timeout" \/ TimeoutOn}

\* A hook process ends. On a cancel, running hooks exit stopped, with no
\* answer. Otherwise the hook exits with its answer; a leftover child that
\* holds stdout open is stopped with the process group unless StopGroupOnExit
\* is off.
Exit(h) ==
    /\ phase = "run"
    /\ status[h] \in {"running", "hung"}
    /\ ( \/
           /\ Stopped
           /\ status' = [status EXCEPT ![h] = "stopped"]
           /\ pending' = [pending EXCEPT ![h] = "-"]
           /\ answer' = IF StoppedAnswers
                          THEN [answer EXCEPT ![h] = "none"]
                          ELSE answer
           /\ childAlive' = [childAlive EXCEPT ![h] = FALSE]
         \/
           /\ ~Stopped
           /\ \E o \in ExitOutcomes(h) :
                /\ status' = [status EXCEPT ![h] = "exited"]
                /\ pending' = [pending EXCEPT ![h] = OutValue(o)]
                /\ answer' = answer
                /\ childAlive' = [childAlive EXCEPT ![h] =
                      (o = "leftover" /\ ~StopGroupOnExit)] )
    /\ UNCHANGED <<phase, matched, ver, result, act, cancelled, badStart,
                   afterCancelStart, afterCancelTool, afterCancelModel,
                   questioned>>

\* fx records what a hook said. A changed hook answers changed without starting.
Answer(h) ==
    /\ phase = "run"
    /\ ~Stopped
    /\ \/
         /\ status[h] = "exited"
         /\ status' = [status EXCEPT ![h] = "answered"]
         /\ answer' = [answer EXCEPT ![h] = pending[h]]
       \/
         /\ status[h] = "changed"
         /\ status' = [status EXCEPT ![h] = "changedAnswered"]
         /\ answer' = [answer EXCEPT ![h] = "changed"]
    /\ UNCHANGED <<phase, matched, pending, ver, childAlive, result, act,
                   cancelled, badStart, afterCancelStart, afterCancelTool,
                   afterCancelModel, questioned>>

BlockingAnswer(h) ==
    answer[h] = "deny"
    \/ (ChangedBlocksOn /\ answer[h] = "changed")
    \/ (answer[h] = "broken" /\ BrokenBlocksOn /\ ~BrokenContinues(h))

MergeResult ==
    IF (\E h \in matched : BlockingAnswer(h)) /\ DenyWins THEN "deny"
    ELSE IF \E h \in matched : answer[h] = "allow" THEN "allow"
    ELSE IF \E h \in matched : BlockingAnswer(h) THEN "deny"
    ELSE "none"

ResultReady ==
    IF WaitAllAnswers
       THEN \A h \in matched : status[h] \in {"new", "answered", "changedAnswered"}
       ELSE \A h \in matched : status[h] \in {"new", "answered", "changedAnswered", "exited"}

AnyAnswer == \E h \in matched : answer[h] # "-"

\* No hook answered (no hook fit, or every fitting hook is new).
NoAnswersToActOn == \A h \in matched : status[h] = "new"

\* Combine all answers. A cancel ends the run as cancelled once every running
\* hook has stopped. Notification never has a Result (unless planted).
Result ==
    /\ phase = "run"
    /\ (Event = "PreToolUse" \/ NotificationActs)
    /\ IF Stopped
         THEN ( /\ \A h \in Hooks : status[h] \notin {"running", "hung"}
                /\ result' = "cancelled" )
         ELSE ( /\ ResultReady
                /\ (ResultNeedsAnswer => AnyAnswer)
                /\ result' = MergeResult )
    /\ phase' = "result"
    /\ UNCHANGED <<matched, status, pending, answer, ver, childAlive, act,
                   cancelled, badStart, afterCancelStart, afterCancelTool,
                   afterCancelModel, questioned>>

ActFor(r) ==
    IF r = "deny" THEN "block"
    ELSE IF r = "allow" THEN "allow"
    ELSE IF r = "none" THEN "ask"
    ELSE "none"

ActChoice == IF cancelled /\ RespectCancel THEN "none" ELSE ActFor(result)

\* fx acts on the result. A cancel keeps the action from happening.
Act ==
    \/ /\ phase = "result"
       /\ (Event = "PreToolUse" \/ NotificationActs)
       /\ act' = ActChoice
       /\ phase' = "done"
       /\ afterCancelStart' = afterCancelStart
       /\ afterCancelTool' = (afterCancelTool
            \/ (cancelled /\ ActChoice \in {"allow", "ask"}))
       /\ afterCancelModel' = (afterCancelModel
            \/ (cancelled /\ ActChoice # "none"))
       /\ UNCHANGED <<matched, status, pending, answer, ver, childAlive,
                      result, cancelled, badStart, questioned>>
    \/ /\ ~ActNeedsResult
       /\ phase = "run"
       /\ \E h \in matched : answer[h] = "deny"
       /\ act' = "block"
       /\ phase' = "done"
       /\ afterCancelStart' = afterCancelStart
       /\ afterCancelTool' = afterCancelTool
       /\ afterCancelModel' = (afterCancelModel \/ cancelled)
       /\ UNCHANGED <<matched, status, pending, answer, ver, childAlive,
                      result, cancelled, badStart, questioned>>
    \/ /\ phase = "run"
       /\ Event = "PreToolUse"
       /\ ~Stopped
       /\ ResultReady
       /\ NoAnswersToActOn
       /\ act' = "ask"
       /\ phase' = "done"
       /\ afterCancelStart' = afterCancelStart
       /\ afterCancelTool' = (afterCancelTool \/ cancelled)
       /\ afterCancelModel' = (afterCancelModel \/ cancelled)
       /\ UNCHANGED <<matched, status, pending, answer, ver, childAlive,
                      result, cancelled, badStart, questioned>>

\* For Notification, fx shows the question without waiting for hooks to exit.
Question ==
    /\ phase = "run"
    /\ Event = "Notification"
    /\ ~questioned
    /\ ~Stopped
    /\ \A h \in matched :
         status[h] \in {"running", "hung", "exited", "answered",
                         "changedAnswered", "stopped", "new"}
    /\ questioned' = TRUE
    /\ UNCHANGED <<phase, matched, status, pending, answer, ver, childAlive,
                   result, act, cancelled, badStart, afterCancelStart,
                   afterCancelTool, afterCancelModel>>

\* For Notification, the run ends after the question and the hooks are done,
\* or after a cancel stopped them.
Finish ==
    /\ phase = "run"
    /\ Event = "Notification"
    /\ ( \/
           /\ questioned
           /\ \A h \in matched :
                status[h] \in {"new", "answered", "changedAnswered", "stopped"}
         \/
           /\ cancelled
           /\ \A h \in Hooks : status[h] \notin {"running", "hung"} )
    /\ phase' = "done"
    /\ UNCHANGED <<matched, status, pending, answer, ver, childAlive, result,
                   act, cancelled, badStart, afterCancelStart, afterCancelTool,
                   afterCancelModel, questioned>>

FxStep ==
    \/ Fire
    \/ Match
    \/ \E h \in Hooks : Trust(h)
    \/ \E h \in Hooks : Start(h)
    \/ \E h \in Hooks : Exit(h)
    \/ \E h \in Hooks : Answer(h)
    \/ Result
    \/ Act
    \/ Question
    \/ Finish

Next == FxStep \/ Cancel \/ \E h \in Hooks : Edit(h)

Spec == Init /\ [][Next]_vars /\ WF_vars(FxStep)

\* Rule 1: a hook that answers deny always blocks the action.
DenyAlwaysBlocks ==
    \A h \in Hooks :
        answer[h] = "deny" => (result \notin {"allow", "none"}
                               /\ act \notin {"allow", "ask"})

\* Rule 10 / Q5: a changed hook blocks the action.
ChangedBlocks ==
    \A h \in Hooks :
        answer[h] = "changed" => (result \notin {"allow", "none"}
                                  /\ act \notin {"allow", "ask"})

\* Rule 2 / Q5: a broken hook blocks PreToolUse unless if_broken says continue.
BrokenBlocks ==
    \A h \in Hooks :
        (answer[h] = "broken" /\ ~BrokenContinues(h)) =>
            (result \notin {"allow", "none"} /\ act \notin {"allow", "ask"})

\* Q4: when a hook started or answered, Act comes after Result; a direct Act
\* only happens when no hook answered (no hook fit, or every hook is new).
NoActBeforeResult ==
    (act # "-") =>
        (result # "-" \/ NoAnswersToActOn)

\* Q3: a result that is not cancelled comes after every started hook answered.
NoResultBeforeAnswers ==
    (result # "-" /\ result # "cancelled") =>
        \A h \in matched : status[h] \in {"new", "answered", "changedAnswered"}

\* Q5 / S07 / S08: a non-cancelled result needs at least one answer.
NoResultWithoutAnswer ==
    (result # "-" /\ result # "cancelled") => AnyAnswer

\* S15: a hook that fx stopped has no answer.
StoppedHookHasNoAnswer ==
    \A h \in Hooks : status[h] = "stopped" => answer[h] = "-"

\* Rule 12 / Q2: Start has a Trust of the same version directly before it.
TrustBeforeStart == ~badStart

\* Rule 8 / Q14: after a cancel, no Start, tool, or model request happens.
NoWorkAfterCancel == ~(afterCancelStart \/ afterCancelTool \/ afterCancelModel)

\* Rule 4 / D7: no process is left when the run ends.
NoProcessLeft ==
    phase = "done" =>
        (\A h \in Hooks : status[h] \notin {"running", "hung"} /\ ~childAlive[h])

\* Rule 6 / Q9: no more than MaxConcurrent hooks run at once.
ConcurrencyBound == RunningCount <= MaxConcurrent

\* S14: Notification has no Result and no Act.
NotificationNoResultOrAct ==
    Event = "Notification" => (result = "-" /\ act = "-")

\* Every run ends.
RunnerEnds == <>(phase = "done")

=============================================================================
