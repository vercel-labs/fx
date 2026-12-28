---------------------------- MODULE HookTurn ----------------------------
(* The code for hooks v2 is not landed yet. This model is written before the
   code, from its spec and tests/tla/drivers/hooks/sequences.md.

   One turn of fx with user hooks in v2: the model loop, the PreToolUse hooks
   around each tool call, the Stop hook on each final reply, several tool calls
   in one model reply, and a person who may cancel at any time.

   The code it will follow, cited by path and name:
     src/core/agent/runtime/orchestrator.zig, processQueuedPromptLoop
       the cancel flag is read after each model reply; the PreToolUse loop
       over the prepared calls breaks once the flag is set; several calls of
       one reply each get their own run; the Stop gate runs the user's Stop
       hooks on the reply, and a continue request reopens the loop
     src/core/agent/runtime/orchestrator.zig, processQueuedPromptLoop
       before prepareToolCallForLifecycle it returns Cancelled when the cancel
       flag is set
     src/core/host/hooks/hooks.zig, run and Outcome
       PreToolUse returns none, allow, or deny; Stop returns none or continue
       with reasons; PermissionDenied is gone in v2
     src/libfx/hooks/, the merge and limits
       a broken PreToolUse hook blocks unless if_broken is continue; a broken
       Stop hook never continues; Stop continues at most 3 times for each
       prompt, and the cap is checked before the Stop hook starts
     src/core/tooling/tool_admission.zig, the hook allow branch
       a hook's allow approves the call once, without the prompt

   Actions: a model call (it asks for one or more tool calls, or gives its
   final reply), a PreToolUse hook start and answer (none, allow, deny, or
   fail), the permission check (the environment picks its result), a Stop
   start and answer (none, continue, or fail), a tool run, the step limit, the
   person's cancel, and the end of a cancelled turn. Each hook start and each
   answer is its own action, so a cancel can come between them. The turn is
   bounded by MaxSteps model calls (agent_step_limit), so the turn ends.

   Modelling choices:
   - A model reply has 1..MaxCalls tool calls, started one after another, or
     is the final reply. A run is the start of the tool: a shell command may
     still run when the next call starts.
   - Every hook is configured, and no configured ask rule overrides an allow.
   - A failed hook is a deny when failBlocks is true (if_broken block), and no
     opinion when failBlocks is false (if_broken continue). The choice is fixed
     for the turn (failBlocks). A failed hook never allows.
   - A cancel sets a flag. Each work action checks the flag before it works:
     a model call, a hook start, a hook answer, and the permission check
     (RespectCancel); a tool run (RunChecksCancel). CancelEnd then ends the
     turn, so a cancelled turn still ends.
   - A tool run records its grant: a hook allow ("hook") or the permission
     check ("permit"). ranNoGrant is set when a run has no grant, or when its
     grant came from a hook that did not answer allow.
   - A Stop answer of fail never continues the turn.
   - The state records one call at a time. Sub-agents, compaction, steering,
     and the other hook events are not modelled.

   Constants select the design or a planted defect:
     MaxSteps            model calls one turn may make
     MaxCalls            tool calls in one model reply (several in v2)
     StopCapOn           TRUE checks the Stop cap in v2
     StopCapCheckFirst   TRUE: the cap is checked before the Stop hook starts;
                         FALSE: only when its answer arrives (defect)
     RespectCancel       TRUE: the work actions that model calls, hook starts and
                         answers, and the permission check stop once the person
                         has cancelled
     FailAllows          FALSE: a failed PreToolUse hook gives no opinion;
                         TRUE: it acts as an allow (defect)
     FailIgnoresBlock    FALSE: a failed hook with if_broken block blocks;
                         TRUE: it gives no opinion and the gate can run it
     DenyHolds           TRUE: a PreToolUse deny blocks; FALSE: it goes to the
                         permission gate (defect)
     RunChecksCancel     TRUE: a tool run checks the cancel flag before it runs *)
EXTENDS Naturals

CONSTANTS MaxSteps, MaxCalls, StopCapOn, StopCapCheckFirst, RespectCancel,
          FailAllows, FailIgnoresBlock, DenyHolds, RunChecksCancel

StopCap == 3   \* src/libfx/hooks/limits.zig: stop_continuations_per_turn

VARIABLES phase,      \* the turn's place; see Phases
          steps,      \* model calls so far
          calls,      \* tool calls left in the current reply (including this one)
          conts,      \* Stop continuations used
          cancelled,  \* the person cancelled (a flag, checked by each work action)
          failBlocks, \* a failed hook is a deny (if_broken = block)
          afterCancel,\* a model call, a hook start, or a tool run happened after a cancel
          verdict,    \* the current call's PreToolUse answer
          grant,      \* how the current call was granted to run
          ranDenied,  \* a call that a PreToolUse hook denied ran
          ranFailedBlocking, \* a call whose blocking broken hook failed ran
          ranNoGrant, \* a call ran with no grant, or with a grant a hook did not give
          stopStartedOverCap \* a Stop hook started when the cap was reached

vars == <<phase, steps, calls, conts, cancelled, failBlocks, afterCancel,
          verdict, grant, ranDenied, ranFailedBlocking, ranNoGrant,
          stopStartedOverCap>>

Phases == {"model", "tool", "tool_hook", "gate", "run",
           "stop", "stop_hook", "done", "cancelled"}
Terminal == {"done", "cancelled"}
Verdicts == {"-", "none", "allow", "deny", "fail"}
Grants == {"none", "hook", "permit"}

\* The work that a cancel stops: a model call, a hook start, a hook answer, and
\* the permission check, once the person has cancelled (RespectCancel).
Stopped == RespectCancel /\ cancelled
\* A tool run checks the cancel flag before it runs (RunChecksCancel).
RunStopped == RunChecksCancel /\ cancelled

NextPhase == IF calls > 1 THEN "tool" ELSE "model"
NextCalls == IF calls > 1 THEN calls - 1 ELSE 0

TypeOK ==
    /\ phase \in Phases
    /\ steps \in 0..MaxSteps
    /\ calls \in 0..MaxCalls
    /\ conts \in 0..MaxSteps
    /\ cancelled \in BOOLEAN
    /\ failBlocks \in BOOLEAN
    /\ afterCancel \in BOOLEAN
    /\ verdict \in Verdicts
    /\ grant \in Grants
    /\ ranDenied \in BOOLEAN
    /\ ranFailedBlocking \in BOOLEAN
    /\ ranNoGrant \in BOOLEAN
    /\ stopStartedOverCap \in BOOLEAN

Init ==
    /\ phase = "model"
    /\ steps = 0
    /\ calls = 0
    /\ conts = 0
    /\ cancelled = FALSE
    /\ failBlocks \in BOOLEAN
    /\ afterCancel = FALSE
    /\ verdict = "-"
    /\ grant = "none"
    /\ ranDenied = FALSE
    /\ ranFailedBlocking = FALSE
    /\ ranNoGrant = FALSE
    /\ stopStartedOverCap = FALSE

\* The person cancels the turn. The flag is set; each work action checks it
\* before it works, so the turn stops at its next check.
Cancel ==
    /\ ~cancelled
    /\ phase \notin Terminal
    /\ cancelled' = TRUE
    /\ UNCHANGED <<phase, steps, calls, conts, failBlocks, afterCancel, verdict,
                   grant, ranDenied, ranFailedBlocking, ranNoGrant,
                   stopStartedOverCap>>

\* A cancelled turn ends in the cancelled phase. This is an action of the turn,
\* so the turn reaches it under the fairness below.
CancelEnd ==
    /\ cancelled
    /\ phase \notin Terminal
    /\ phase' = "cancelled"
    /\ UNCHANGED <<steps, calls, conts, cancelled, failBlocks, afterCancel,
                   verdict, grant, ranDenied, ranFailedBlocking, ranNoGrant,
                   stopStartedOverCap>>

\* A model call. The model gives its final reply, or replies with 1..MaxCalls
\* tool calls.
CallModel ==
    /\ phase = "model"
    /\ steps < MaxSteps
    /\ ~Stopped
    /\ steps' = steps + 1
    /\ afterCancel' = (afterCancel \/ cancelled)
    /\ ( \/ /\ phase' = "stop"
            /\ calls' = 0
         \/ /\ \E n \in 1..MaxCalls :
                 /\ phase' = "tool"
                 /\ calls' = n )
    /\ UNCHANGED <<conts, cancelled, failBlocks, verdict, grant, ranDenied,
                   ranFailedBlocking, ranNoGrant, stopStartedOverCap>>

\* The step limit ends the turn (agent_step_limit).
StepLimit ==
    /\ phase = "model"
    /\ steps = MaxSteps
    /\ phase' = "done"
    /\ UNCHANGED <<steps, calls, conts, cancelled, failBlocks, afterCancel,
                   verdict, grant, ranDenied, ranFailedBlocking, ranNoGrant,
                   stopStartedOverCap>>

\* The final reply goes to the Stop hook when the cap has room. A capped turn
\* ends without starting it. The fourth time is Fire then Act end, with no
\* match and no start, because the limit is checked before the hook starts.
StopBegin ==
    /\ phase = "stop"
    /\ ~Stopped
    /\ IF StopCapOn /\ StopCapCheckFirst /\ conts >= StopCap
         THEN (phase' = "done"
               /\ afterCancel' = afterCancel
               /\ stopStartedOverCap' = stopStartedOverCap)
         ELSE (phase' = "stop_hook"
               /\ afterCancel' = (afterCancel \/ cancelled)
               /\ stopStartedOverCap' = (stopStartedOverCap \/ (conts >= StopCap)))
    /\ UNCHANGED <<steps, calls, conts, cancelled, failBlocks, verdict, grant,
                   ranDenied, ranFailedBlocking, ranNoGrant>>

\* Can a Stop answer of continue add a continuation? With the cap checked before
\* the start, the hook only runs below the cap; in the planted late-check defect
\* the answer refuses to go past the cap.
CanContinue ==
    ~(StopCapOn /\ ~StopCapCheckFirst) \/ (conts < StopCap)

\* The Stop hook answers. A continue answer reopens the loop. A failed hook
\* never continues the turn.
StopAnswer ==
    /\ phase = "stop_hook"
    /\ ~Stopped
    /\ (\E answer \in {"none", "continue", "fail"}:
          IF answer = "continue" /\ CanContinue
            THEN (conts' = conts + 1 /\ phase' = "model" /\ calls' = 0)
            ELSE (conts' = conts /\ phase' = "done" /\ calls' = 0))
    /\ UNCHANGED <<steps, cancelled, failBlocks, afterCancel, verdict, grant,
                   ranDenied, ranFailedBlocking, ranNoGrant,
                   stopStartedOverCap>>

\* A PreToolUse hook starts for the current call.
ToolStart ==
    /\ phase = "tool"
    /\ ~Stopped
    /\ phase' = "tool_hook"
    /\ afterCancel' = (afterCancel \/ cancelled)
    /\ verdict' = "-"
    /\ grant' = "none"
    /\ UNCHANGED <<steps, calls, conts, cancelled, failBlocks, ranDenied,
                   ranFailedBlocking, ranNoGrant, stopStartedOverCap>>

\* The PreToolUse hook answers. deny blocks the call. allow runs it, approved by
\* the hook. none, and a failed hook with if_broken continue, leave it to the
\* permission check. A failed hook with if_broken block blocks the call.
ToolAnswer ==
    /\ phase = "tool_hook"
    /\ ~Stopped
    /\ (\E answer \in {"none", "allow", "deny", "fail"}:
          /\ verdict' = answer
          /\ IF answer = "allow"
               THEN (phase' = "run" /\ calls' = calls /\ grant' = "hook")
             ELSE IF answer = "deny" /\ DenyHolds
               THEN (phase' = NextPhase /\ calls' = NextCalls /\ grant' = "none")
             ELSE IF answer = "deny" /\ ~DenyHolds
               THEN (phase' = "gate" /\ calls' = calls /\ grant' = "none")
             ELSE IF answer = "fail" /\ failBlocks
               THEN IF FailIgnoresBlock
                 THEN (phase' = "gate" /\ calls' = calls /\ grant' = "none")
                 ELSE (phase' = NextPhase /\ calls' = NextCalls /\ grant' = "none")
             ELSE IF answer = "fail" /\ FailAllows
               THEN (phase' = "run" /\ calls' = calls /\ grant' = "hook")
             ELSE (phase' = "gate" /\ calls' = calls /\ grant' = "none"))
    /\ UNCHANGED <<steps, conts, cancelled, failBlocks, afterCancel,
                   ranDenied, ranFailedBlocking, ranNoGrant, stopStartedOverCap>>

\* The permission check. Its result is the environment's choice. PermissionDenied
\* is not part of v2; a denied call simply does not run.
Gate ==
    /\ phase = "gate"
    /\ ~Stopped
    /\ afterCancel' = (afterCancel \/ cancelled)
    /\ ( \/ /\ phase' = "run"
            /\ grant' = "permit"
            /\ calls' = calls
         \/ /\ phase' = NextPhase
            /\ calls' = NextCalls
            /\ grant' = grant )
    /\ UNCHANGED <<steps, conts, cancelled, failBlocks, verdict, ranDenied,
                   ranFailedBlocking, ranNoGrant, stopStartedOverCap>>

\* The tool runs. It records the safety facts the invariants check. The run
\* checks the cancel flag first (RunChecksCancel); a run that ignores it is
\* recorded as work after a cancel.
RunTool ==
    /\ phase = "run"
    /\ ~RunStopped
    /\ phase' = NextPhase
    /\ calls' = NextCalls
    /\ ranDenied' = (ranDenied \/ (verdict = "deny"))
    /\ ranFailedBlocking' = (ranFailedBlocking
          \/ (verdict = "fail" /\ failBlocks))
    /\ ranNoGrant' = (ranNoGrant \/ (grant = "none")
          \/ ((grant = "hook") /\ (verdict # "allow")))
    /\ afterCancel' = (afterCancel \/ cancelled)
    /\ UNCHANGED <<steps, conts, cancelled, failBlocks, verdict, grant,
                   stopStartedOverCap>>

TurnStep == CallModel \/ StepLimit \/ StopBegin \/ StopAnswer \/ ToolStart
            \/ ToolAnswer \/ Gate \/ RunTool \/ CancelEnd

Next == Cancel \/ TurnStep

\* The turn's own steps are fair, and so is the end of a cancelled turn. The
\* person's cancel is not assumed to happen.
Spec == Init /\ [][Next]_vars /\ WF_vars(TurnStep)

\* The Stop continuations never pass the cap.
StopCapBound == conts <= StopCap

\* The Stop cap is checked before the Stop hook starts: no Stop hook starts at
\* or above the cap.
StopStartsBelowCap == ~stopStartedOverCap

\* A tool that a PreToolUse hook denied never runs.
NoDeniedRun == ~ranDenied

\* A failed PreToolUse hook with if_broken block never lets its call run.
BrokenHookBlocks == ~ranFailedBlocking

\* A tool runs only with a grant: the permission check, or a hook that allowed it.
ToolRunsWithGrant == ~ranNoGrant

\* No model call, hook start, or tool run happens after a cancel. A cancel sets a
\* flag that each of these checks first (Stopped and RunStopped); a planted defect
\* that drops one of those checks lets its work run after the cancel, and this
\* invariant catches it.
NoWorkAfterCancel == ~afterCancel

\* Every turn reaches done or cancelled.
TurnEnds == <>(phase \in Terminal)

=============================================================================
