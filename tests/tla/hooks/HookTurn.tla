---------------------------- MODULE HookTurn ----------------------------
(* One turn of fx with user hooks: the model loop, the PreToolUse and
   PermissionDenied hooks around each tool call, the Stop hook on each final
   reply, and a person who may cancel at any time.

   The code it follows, cited by path and name:
     src/core/agent/runtime/orchestrator.zig, processQueuedPromptLoop
       the cancel flag is read after each model reply; the PreToolUse loop
       over the prepared calls breaks once the flag is set or a hook returns
       continue: false (stopReason); the Stop gate runs the user's Stop hooks
       on the reply, and a continue request reopens the loop
     src/core/agent/runtime/tool_batch.zig, StepBatchState.stop_reason
       when a PreToolUse hook sets continue: false (stopReason), remaining
       unstarted sibling tool calls in the step are halted and excluded from
       PostToolBatch, and the turn ends after the step
     src/core/agent/runtime/lifecycle.zig, dispatchPreToolUseCheckpoint and
       prepareToolCallFromCheckpoint
       each returns Cancelled before a call, when the cancel flag is set
     src/core/agent/runtime/user_hooks.zig: sessionStart, permissionDenied,
       stop, preToolUse, stopCap, and max_denied_retries
       each cap is checked before its hook starts; a retry or a continue answer
       adds one; deny blocks the call; allow sets the permission hint; a
       cancelled SessionStart (or SubagentStart) unmarks the session so the
       next turn retries it
     src/hooks/protocol.zig, readOutput
       strict exit-code rules: exit 0 parses a stdout JSON object starting with
       '{' after ASCII whitespace trim (rejecting NUL bytes, duplicate keys, or
       excess nesting depth as invalid output) or takes plain text context on
       events that accept it; exit 2 maps to the event's deny, continue,
       context, or stop outcome (except missing-script stderr on Stop and
       SubagentStop, which stays a failure); any other non-zero exit code
       (including exit 1) is a failure and its stdout JSON is never parsed
     src/hooks/engine.zig, Engine.run, and src/hooks/merge.zig, clearGranting
       cancellation stops the hook chain before starting remaining matching
       hooks and returns a non-granting outcome marked cancelled
     src/core/tooling/tool_admission.zig, the hook_permission == .allow branch
       a hook's allow approves the call once, without the prompt
     src/hooks/merge.zig, the failure arm of the merge
       a failed hook is a deny when it is set to block, and no opinion when it
       is set to proceed: a failure never allows
     src/hooks/limits.zig: stop_continuations_per_turn = 3

   Actions: an optional first-turn SessionStart hook, a model call (it asks for
   one or two sibling tool calls, or gives its final reply), a PreToolUse
   answer (none, allow, deny, fail, stop for continue: false, or chain_cancel
   for a cancel mid-chain), the permission check (the environment picks its
   result), a PermissionDenied answer (retry or not), a Stop answer (none,
   continue, or fail), a tool run, the step limit, the person's cancel, and the
   end of a cancelled turn. Each hook start and each answer is its own action,
   so a cancel can come between them. The turn is bounded by MaxSteps model
   calls (agent_step_limit); every loop back to the model takes one, so the
   turn ends.

   Modelling choices:
   - Every hook is configured, and no configured ask rule overrides an allow.
   - A failed hook is a deny when its on_failure is block, and no opinion when
     it is proceed (on_failure remains one of the 6 hook keys in
     src/hooks/config.zig). The choice is fixed for the turn (failBlocks).
   - A cancel sets a flag. Each work action checks the flag before it works:
     SessionStart, a model call, a hook start, a hook answer, and the
     permission check (RespectCancel); a tool run (RunChecksCancel). CancelEnd
     then ends the turn, unmarking an unfinished SessionStart so the next turn
     retries it, so a cancelled turn still ends.
   - A tool run records its grant: a hook allow ("hook") or the permission
     check ("permit"). ranNoGrant is set when a run has no grant, or when its
     grant came from a hook that did not answer allow (including a failure or a
     cancelled chain).
   - A Stop answer of fail never continues the turn.
   - A model step has at most two sibling tool calls (one in flight plus an
     optional unstarted sibling) to check continue: false sibling halting.
     Sub-agents, compaction, steering, and the other hook events are not
     modelled.

   Constants select the design or a planted defect:
     MaxSteps              model calls one turn may make
     StopCapOn             TRUE checks the Stop cap before the Stop hook starts
     RespectCancel         TRUE: work actions stop once the person has cancelled
     FailAllows            FALSE: a failed PreToolUse hook gives no opinion
     RetryCapOn            TRUE checks the PermissionDenied cap before its hook
     RunChecksCancel       TRUE: a tool run checks the cancel flag before running
     HaltSiblingsOnStop    TRUE: PreToolUse continue: false halts unstarted
                           sibling calls in the same step
     CancelClearsGrant     TRUE: cancelling mid-chain clears any earlier hook
                           grant (Engine.run + merge.clearGranting)
     UnmarkSessionOnCancel TRUE: cancelling SessionStart unmarks the session so
                           the next turn retries it *)
EXTENDS Naturals

CONSTANTS MaxSteps, StopCapOn, RespectCancel, FailAllows, RetryCapOn,
          RunChecksCancel, HaltSiblingsOnStop, CancelClearsGrant,
          UnmarkSessionOnCancel

StopCap == 3   \* src/hooks/limits.zig: stop_continuations_per_turn
RetryCap == 3  \* src/hooks/limits.zig: max_denied_retries

VARIABLES phase,            \* the turn's place; see Phases
          steps,            \* model calls so far
          conts,            \* Stop continuations used
          retries,          \* PermissionDenied retries used
          cancelled,        \* the person cancelled (a flag, checked by each work action)
          failBlocks,       \* a failed hook is a deny (on_failure = block)
          afterCancel,      \* a model call, a hook start, or a tool run happened after a cancel
          verdict,          \* the current call's PreToolUse answer
          grant,            \* how the current call was granted to run
          ranDenied,        \* a call that a PreToolUse hook denied ran
          ranNoGrant,       \* a call ran with no grant, or with a grant a hook did not give
          hasSibling,       \* an unstarted sibling tool call remains in the current step
          stopHalted,       \* a PreToolUse hook returned continue: false (stopReason)
          ranAfterStop,     \* a sibling call started after continue: false
          sessionMarked,    \* Runtime recorded SessionStart as started for this session
          sessionCompleted  \* SessionStart finished without cancellation

vars == <<phase, steps, conts, retries, cancelled, failBlocks, afterCancel,
          verdict, grant, ranDenied, ranNoGrant, hasSibling, stopHalted,
          ranAfterStop, sessionMarked, sessionCompleted>>

Phases == {"session", "session_hook", "model", "tool", "tool_hook", "gate",
           "perm_hook", "run", "stop", "stop_hook", "done", "cancelled"}
Terminal == {"done", "cancelled"}
Verdicts == {"-", "none", "allow", "deny", "fail", "stop", "chain_cancel"}
Grants == {"none", "hook", "permit"}

\* The work that a cancel stops: SessionStart, a model call, a hook start, a hook
\* answer, and the permission check, once the person has cancelled (RespectCancel).
Stopped == RespectCancel /\ cancelled
\* A tool run checks the cancel flag before it runs (RunChecksCancel).
RunStopped == RunChecksCancel /\ cancelled

AdvanceAfterCall ==
    IF hasSibling
      THEN (phase' = "tool" /\ hasSibling' = FALSE)
      ELSE (phase' = (IF stopHalted THEN "done" ELSE "model") /\ hasSibling' = FALSE)

TypeOK ==
    /\ phase \in Phases
    /\ steps \in 0..MaxSteps
    /\ conts \in 0..MaxSteps
    /\ retries \in 0..(2 * MaxSteps)
    /\ cancelled \in BOOLEAN
    /\ failBlocks \in BOOLEAN
    /\ afterCancel \in BOOLEAN
    /\ verdict \in Verdicts
    /\ grant \in Grants
    /\ ranDenied \in BOOLEAN
    /\ ranNoGrant \in BOOLEAN
    /\ hasSibling \in BOOLEAN
    /\ stopHalted \in BOOLEAN
    /\ ranAfterStop \in BOOLEAN
    /\ sessionMarked \in BOOLEAN
    /\ sessionCompleted \in BOOLEAN

Init ==
    /\ \/ /\ phase = "session"
          /\ sessionMarked = FALSE
          /\ sessionCompleted = FALSE
       \/ /\ phase = "model"
          /\ sessionMarked = TRUE
          /\ sessionCompleted = TRUE
    /\ steps = 0
    /\ conts = 0
    /\ retries = 0
    /\ cancelled = FALSE
    /\ failBlocks \in BOOLEAN
    /\ afterCancel = FALSE
    /\ verdict = "-"
    /\ grant = "none"
    /\ ranDenied = FALSE
    /\ ranNoGrant = FALSE
    /\ hasSibling = FALSE
    /\ stopHalted = FALSE
    /\ ranAfterStop = FALSE

\* TurnHooks.sessionStart marks the session and starts SessionStart hooks on the
\* first turn.
SessionBegin ==
    /\ phase = "session"
    /\ ~Stopped
    /\ phase' = "session_hook"
    /\ sessionMarked' = TRUE
    /\ afterCancel' = (afterCancel \/ cancelled)
    /\ UNCHANGED <<steps, conts, retries, cancelled, failBlocks, verdict, grant,
                   ranDenied, ranNoGrant, hasSibling, stopHalted, ranAfterStop,
                   sessionCompleted>>

\* SessionStart finished without cancellation; the turn proceeds to the model.
SessionComplete ==
    /\ phase = "session_hook"
    /\ ~Stopped
    /\ phase' = "model"
    /\ sessionCompleted' = TRUE
    /\ UNCHANGED <<steps, conts, retries, cancelled, failBlocks, afterCancel,
                   verdict, grant, ranDenied, ranNoGrant, hasSibling, stopHalted,
                   ranAfterStop, sessionMarked>>

\* The person cancels the turn. The flag is set; each work action checks it
\* before it works, so the turn stops at its next check.
Cancel ==
    /\ ~cancelled
    /\ phase \notin Terminal
    /\ cancelled' = TRUE
    /\ UNCHANGED <<phase, steps, conts, retries, failBlocks, afterCancel, verdict,
                   grant, ranDenied, ranNoGrant, hasSibling, stopHalted,
                   ranAfterStop, sessionMarked, sessionCompleted>>

\* A cancelled turn ends in the cancelled phase. If SessionStart was in flight,
\* TurnHooks.sessionStart unmarks the session so the next turn retries it.
CancelEnd ==
    /\ cancelled
    /\ phase \notin Terminal
    /\ phase' = "cancelled"
    /\ sessionMarked' = IF phase = "session_hook" /\ ~sessionCompleted /\ UnmarkSessionOnCancel
                          THEN FALSE ELSE sessionMarked
    /\ UNCHANGED <<steps, conts, retries, cancelled, failBlocks, afterCancel,
                   verdict, grant, ranDenied, ranNoGrant, hasSibling, stopHalted,
                   ranAfterStop, sessionCompleted>>

\* A model call. The model asks for one or two sibling tool calls, or gives its final reply.
CallModel ==
    /\ phase = "model"
    /\ steps < MaxSteps
    /\ ~Stopped
    /\ steps' = steps + 1
    /\ afterCancel' = (afterCancel \/ cancelled)
    /\ \/ /\ phase' = "stop"
          /\ hasSibling' = FALSE
       \/ /\ phase' = "tool"
          /\ hasSibling' \in BOOLEAN
    /\ UNCHANGED <<conts, retries, cancelled, failBlocks, verdict, grant,
                   ranDenied, ranNoGrant, stopHalted, ranAfterStop,
                   sessionMarked, sessionCompleted>>

\* The step limit ends the turn (agent_step_limit).
StepLimit ==
    /\ phase = "model"
    /\ steps = MaxSteps
    /\ phase' = "done"
    /\ UNCHANGED <<steps, conts, retries, cancelled, failBlocks, afterCancel,
                   verdict, grant, ranDenied, ranNoGrant, hasSibling, stopHalted,
                   ranAfterStop, sessionMarked, sessionCompleted>>

\* The final reply goes to the Stop hook when the cap has room. A capped turn
\* ends without starting it (src/core/agent/runtime/user_hooks.zig, stop).
StopBegin ==
    /\ phase = "stop"
    /\ ~Stopped
    /\ IF StopCapOn /\ conts >= StopCap
         THEN (phase' = "done" /\ afterCancel' = afterCancel)
         ELSE (phase' = "stop_hook" /\ afterCancel' = (afterCancel \/ cancelled))
    /\ UNCHANGED <<steps, conts, retries, cancelled, failBlocks, verdict, grant,
                   ranDenied, ranNoGrant, hasSibling, stopHalted, ranAfterStop,
                   sessionMarked, sessionCompleted>>

\* The Stop hook answers. A continue answer reopens the loop. A failed hook
\* never continues the turn.
StopAnswer ==
    /\ phase = "stop_hook"
    /\ ~Stopped
    /\ (\E answer \in {"none", "continue", "fail"}:
          IF answer = "continue"
            THEN (conts' = conts + 1 /\ phase' = "model")
            ELSE (conts' = conts /\ phase' = "done"))
    /\ UNCHANGED <<steps, retries, cancelled, failBlocks, afterCancel, verdict,
                   grant, ranDenied, ranNoGrant, hasSibling, stopHalted,
                   ranAfterStop, sessionMarked, sessionCompleted>>

\* A PreToolUse hook starts for the call the model asked for.
ToolStart ==
    /\ phase = "tool"
    /\ ~Stopped
    /\ phase' = "tool_hook"
    /\ afterCancel' = (afterCancel \/ cancelled)
    /\ ranAfterStop' = (ranAfterStop \/ stopHalted)
    /\ verdict' = "-"
    /\ grant' = "none"
    /\ UNCHANGED <<steps, conts, retries, cancelled, failBlocks, ranDenied,
                   ranNoGrant, hasSibling, stopHalted, sessionMarked,
                   sessionCompleted>>

\* The PreToolUse hook answers. deny blocks the call. allow runs it, approved by
\* the hook. stop (continue: false / stopReason) halts unstarted siblings in the
\* step and ends the turn. chain_cancel models cancellation mid-chain after an
\* earlier hook answered allow: Engine.run clears granting fields. none, and a
\* failed hook with proceed, leave it to the permission check. A failed hook with
\* block denies the call.
ToolAnswer ==
    /\ phase = "tool_hook"
    /\ ~Stopped
    /\ (\E answer \in {"none", "allow", "deny", "fail", "stop", "chain_cancel"}:
          /\ verdict' = answer
          /\ IF answer = "allow"
               THEN (phase' = "run" /\ grant' = "hook"
                     /\ UNCHANGED <<cancelled, hasSibling, stopHalted>>)
             ELSE IF answer = "stop"
               THEN /\ stopHalted' = TRUE
                    /\ grant' = "none"
                    /\ UNCHANGED cancelled
                    /\ IF HaltSiblingsOnStop \/ ~hasSibling
                         THEN (phase' = "done" /\ hasSibling' = FALSE)
                         ELSE (phase' = "tool" /\ hasSibling' = FALSE)
             ELSE IF answer = "chain_cancel"
               THEN IF CancelClearsGrant
                      THEN (phase' = "cancelled" /\ cancelled' = TRUE
                            /\ grant' = "none" /\ hasSibling' = FALSE
                            /\ UNCHANGED stopHalted)
                      ELSE (phase' = "run" /\ grant' = "hook"
                            /\ UNCHANGED <<cancelled, hasSibling, stopHalted>>)
             ELSE IF answer = "deny" \/ (answer = "fail" /\ failBlocks)
               THEN (grant' = "none" /\ AdvanceAfterCall
                     /\ UNCHANGED <<cancelled, stopHalted>>)
             ELSE IF answer = "fail" /\ FailAllows
               THEN (phase' = "run" /\ grant' = "hook"
                     /\ UNCHANGED <<cancelled, hasSibling, stopHalted>>)
             ELSE (phase' = "gate" /\ grant' = "none"
                   /\ UNCHANGED <<cancelled, hasSibling, stopHalted>>))
    /\ UNCHANGED <<steps, conts, retries, failBlocks, afterCancel,
                   ranDenied, ranNoGrant, ranAfterStop, sessionMarked,
                   sessionCompleted>>

\* The permission check. Its result is the environment's choice. A denied call
\* starts the PermissionDenied hook while the cap has room
\* (src/core/agent/runtime/user_hooks.zig, permissionDenied).
Gate ==
    /\ phase = "gate"
    /\ ~Stopped
    /\ (\E permitted \in BOOLEAN:
          IF permitted
            THEN (phase' = "run" /\ grant' = "permit" /\ afterCancel' = afterCancel
                  /\ UNCHANGED hasSibling)
          ELSE IF (~RetryCapOn) \/ (retries < RetryCap)
            THEN (phase' = "perm_hook" /\ grant' = grant
                  /\ afterCancel' = (afterCancel \/ cancelled)
                  /\ UNCHANGED hasSibling)
            ELSE (grant' = grant /\ afterCancel' = afterCancel /\ AdvanceAfterCall))
    /\ UNCHANGED <<steps, conts, retries, cancelled, failBlocks, verdict,
                   ranDenied, ranNoGrant, stopHalted, ranAfterStop,
                   sessionMarked, sessionCompleted>>

\* The PermissionDenied hook answers. A retry lets the model ask again.
PermAnswer ==
    /\ phase = "perm_hook"
    /\ ~Stopped
    /\ (\E retry \in BOOLEAN:
          retries' = IF retry THEN retries + 1 ELSE retries)
    /\ AdvanceAfterCall
    /\ UNCHANGED <<steps, conts, cancelled, failBlocks, afterCancel, verdict,
                   grant, ranDenied, ranNoGrant, stopHalted, ranAfterStop,
                   sessionMarked, sessionCompleted>>

\* The tool runs. It records the two safety facts the invariants check. The run
\* checks the cancel flag first (RunChecksCancel); a run that ignores it is
\* recorded as work after a cancel.
RunTool ==
    /\ phase = "run"
    /\ ~RunStopped
    /\ AdvanceAfterCall
    /\ ranDenied' = (ranDenied \/ (verdict = "deny"))
    /\ ranNoGrant' = (ranNoGrant \/ (grant = "none") \/ ((grant = "hook") /\ (verdict # "allow")))
    /\ afterCancel' = (afterCancel \/ cancelled)
    /\ UNCHANGED <<steps, conts, retries, cancelled, failBlocks, verdict, grant,
                   stopHalted, ranAfterStop, sessionMarked, sessionCompleted>>

TurnStep == SessionBegin \/ SessionComplete \/ CallModel \/ StepLimit \/ StopBegin
            \/ StopAnswer \/ ToolStart \/ ToolAnswer \/ Gate \/ PermAnswer
            \/ RunTool \/ CancelEnd

Next == Cancel \/ TurnStep

\* The turn's own steps are fair, and so is the end of a cancelled turn. The
\* person's cancel is not assumed to happen.
Spec == Init /\ [][Next]_vars /\ WF_vars(TurnStep)

\* The Stop continuations never pass the cap.
StopCapBound == conts <= StopCap

\* The PermissionDenied retries never pass the cap.
RetryCapBound == retries <= RetryCap

\* A tool that a PreToolUse hook denied never runs.
NoDeniedRun == ~ranDenied

\* A tool runs only with a grant: the permission check, or a hook that allowed it.
ToolRunsWithGrant == ~ranNoGrant

\* No unstarted sibling call starts after a PreToolUse hook returned continue: false.
NoSiblingAfterStop == ~ranAfterStop

\* A SessionStart hook cancelled before finishing leaves the session unmarked so
\* the next turn retries it.
CancelledSessionStartUnmarked == (phase = "cancelled" /\ ~sessionCompleted) => ~sessionMarked

\* No model call, hook start, or tool run happens after a cancel. A cancel sets a
\* flag that each of these checks first (Stopped and RunStopped); a planted defect
\* that drops one of those checks lets its work run after the cancel, and this
\* invariant catches it.
NoWorkAfterCancel == ~afterCancel

\* Every turn reaches done or cancelled.
TurnEnds == <>(phase \in Terminal)

=============================================================================
