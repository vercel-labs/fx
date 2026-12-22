--------------------------- MODULE AcpConfigHook ---------------------------
(* Off-thread ACP config and model-switch hooks: the reader thread, the
   single-slot loop_job worker, the wake pipe ordering, request cancellation,
   and the session generation fence.

   The code it follows, cited by path and name:
     src/acp/server.zig: ConfigHookWork, PendingConfigHook, startConfigHook,
       writeConfigHookBusy, discardPendingConfigHook, takeEndedConfigHook, and
       session_generation
       at most one config hook runs at a time; a concurrent change request gets
       JSON-RPC -32600 (Invalid request) without touching the running slot.
       $/cancel_request calls discardPendingConfigHook, requests worker
       cancellation, marks pending.discarded, and replies -32800 (Request
       cancelled) once. session/close calls discardPendingConfigHook and
       increments session_generation. takeEndedConfigHook runs strictly on the
       reader thread and drops any discarded, stale-generation, or closed-session
       result without committing or replying a second time.
     src/acp/catalog_update.zig: waitPlan and wakeReaderUnconditional
       waitPlan returns .take_now when config_hook is .ended and promotes
       .read_input to .wait_both when config_hook is .running, independent of
       client_config_option_updates.
     src/core/shared/loop_job.zig: Task.run and signalWakeFd
       Task.run copies wake_fd locally, executes done.store(true, .release),
       and then writes a byte to wake_fd so the reader cannot miss completion.

   Constants select the design or a planted defect:
     MaxReqs           configuration requests in the trace
     MaxGen            maximum session generation counter
     RejectConcurrent  TRUE: reject a request while the slot is busy (-32600);
                       FALSE: overwrite the active slot
     WakeAfterDone     TRUE: write wake_fd after setting done;
                       FALSE: write wake_fd before setting done (lost wake)
     FenceGeneration   TRUE: takeEndedConfigHook drops mismatched generations;
                       FALSE: ignores session_generation on commit
     CheckDiscarded    TRUE: takeEndedConfigHook skips discarded pending hooks;
                       FALSE: commits/replies again after $/cancel_request
     DiscardOnClose    TRUE: session/close marks pending discarded and replies
                       -32800; FALSE: leaves generation fence to guard commit *)
EXTENDS Naturals

CONSTANTS MaxReqs, MaxGen, RejectConcurrent, WakeAfterDone,
          FenceGeneration, CheckDiscarded, DiscardOnClose

Reqs == 1..MaxReqs
NoReq == 0
Results == {"none", "allowed", "refused", "cancelled"}
ReplyKinds == {"none", "ok", "refused", "busy", "cancelled"}

VARIABLES nextReq,          \* next request id to issue
          gen,              \* ServerState.session_generation
          sessionOpen,      \* TRUE while active_session is present
          reader,           \* "idle" (in loop) or "waiting" (blocked in poll)
          jobState,         \* "empty", "running", or "done"
          jobWakeSent,      \* worker has written wake_fd for the current job
          jobResult,        \* outcome stored in ConfigHookWork before done
          wakePending,      \* unread wake byte waiting in catalog_wake
          pendingReq,       \* PendingConfigHook request id, or NoReq
          pendingGen,       \* PendingConfigHook.session_generation
          pendingDiscarded, \* PendingConfigHook.discarded
          cancelFlag,       \* loop_job cooperative cancel atomic
          replies,          \* number of JSON-RPC replies emitted per request
          lastReply,        \* last reply kind emitted per request
          reqCancelled,     \* $/cancel_request arrived for request r
          committed,        \* staged mutation was committed for request r
          badCommit,        \* commit happened for a discarded or stale request
          slotOverwrite     \* a second job overwrote an occupied slot

jobVars == <<jobState, jobWakeSent, jobResult, wakePending>>
pendVars == <<pendingReq, pendingGen, pendingDiscarded, cancelFlag>>
statVars == <<replies, lastReply, reqCancelled, committed, badCommit, slotOverwrite>>
vars == <<nextReq, gen, sessionOpen, reader, jobVars, pendVars, statVars>>

TypeOK ==
    /\ nextReq \in 1..(MaxReqs + 1)
    /\ gen \in 0..MaxGen
    /\ sessionOpen \in BOOLEAN
    /\ reader \in {"idle", "waiting"}
    /\ jobState \in {"empty", "running", "done"}
    /\ jobWakeSent \in BOOLEAN
    /\ jobResult \in Results
    /\ wakePending \in BOOLEAN
    /\ pendingReq \in Reqs \cup {NoReq}
    /\ pendingGen \in 0..MaxGen
    /\ pendingDiscarded \in BOOLEAN
    /\ cancelFlag \in BOOLEAN
    /\ replies \in [Reqs -> 0..3]
    /\ lastReply \in [Reqs -> ReplyKinds]
    /\ reqCancelled \in [Reqs -> BOOLEAN]
    /\ committed \in [Reqs -> BOOLEAN]
    /\ badCommit \in BOOLEAN
    /\ slotOverwrite \in BOOLEAN

Init ==
    /\ nextReq = 1
    /\ gen = 0
    /\ sessionOpen = TRUE
    /\ reader = "idle"
    /\ jobState = "empty"
    /\ jobWakeSent = FALSE
    /\ jobResult = "none"
    /\ wakePending = FALSE
    /\ pendingReq = NoReq
    /\ pendingGen = 0
    /\ pendingDiscarded = FALSE
    /\ cancelFlag = FALSE
    /\ replies = [r \in Reqs |-> 0]
    /\ lastReply = [r \in Reqs |-> "none"]
    /\ reqCancelled = [r \in Reqs |-> FALSE]
    /\ committed = [r \in Reqs |-> FALSE]
    /\ badCommit = FALSE
    /\ slotOverwrite = FALSE

\* Reader receives a session/set_mode or session/set_config_option request.
SubmitConfig ==
    /\ reader = "idle"
    /\ sessionOpen
    /\ nextReq <= MaxReqs
    /\ LET r == nextReq IN
       IF jobState # "empty" /\ RejectConcurrent
         THEN /\ nextReq' = r + 1
              /\ replies' = [replies EXCEPT ![r] = @ + 1]
              /\ lastReply' = [lastReply EXCEPT ![r] = "busy"]
              /\ UNCHANGED <<gen, sessionOpen, reader, jobVars, pendVars,
                             reqCancelled, committed, badCommit, slotOverwrite>>
         ELSE /\ nextReq' = r + 1
              /\ slotOverwrite' = (slotOverwrite \/ jobState # "empty")
              /\ jobState' = "running"
              /\ jobWakeSent' = FALSE
              /\ jobResult' = "none"
              /\ pendingReq' = r
              /\ pendingGen' = gen
              /\ pendingDiscarded' = FALSE
              /\ cancelFlag' = FALSE
              /\ UNCHANGED <<gen, sessionOpen, reader, wakePending,
                             replies, lastReply, reqCancelled, committed, badCommit>>

\* Worker stores done = true with its outcome (after wake_fd only in the mutant).
WorkerStoreDone ==
    /\ jobState = "running"
    /\ WakeAfterDone \/ jobWakeSent
    /\ jobState' = "done"
    /\ jobResult' \in (IF cancelFlag THEN {"allowed", "refused", "cancelled"}
                       ELSE {"allowed", "refused"})
    /\ UNCHANGED <<nextReq, gen, sessionOpen, reader, jobWakeSent, wakePending,
                   pendVars, statVars>>

\* Worker writes a byte to catalog_wake via wakeReaderUnconditional.
WorkerSignalWake ==
    /\ ~jobWakeSent
    /\ (WakeAfterDone /\ jobState = "done") \/ (~WakeAfterDone /\ jobState = "running")
    /\ jobWakeSent' = TRUE
    /\ wakePending' = TRUE
    /\ UNCHANGED <<nextReq, gen, sessionOpen, reader, jobState, jobResult,
                   pendVars, statVars>>

\* Reader blocks in poll on stdin + catalog_wake when config_hook is .running
\* (waitPlan returns .take_now when .ended, so ReaderWait never fires for .done).
ReaderWait ==
    /\ reader = "idle"
    /\ jobState = "running"
    /\ ~wakePending
    /\ reader' = "waiting"
    /\ UNCHANGED <<nextReq, gen, sessionOpen, jobVars, pendVars, statVars>>

\* Reader drains a pending byte from catalog_wake and returns to the loop.
ReaderDrainWake ==
    /\ wakePending
    /\ wakePending' = FALSE
    /\ reader' = "idle"
    /\ UNCHANGED <<nextReq, gen, sessionOpen, jobState, jobWakeSent, jobResult,
                   pendVars, statVars>>

\* Reader takes a completed config hook job strictly on the reader thread.
TakeEnded ==
    /\ reader = "idle"
    /\ jobState = "done"
    /\ jobState' = "empty"
    /\ jobWakeSent' = FALSE
    /\ jobResult' = "none"
    /\ pendingReq' = NoReq
    /\ pendingGen' = 0
    /\ pendingDiscarded' = FALSE
    /\ cancelFlag' = FALSE
    /\ LET r == pendingReq
           stale == ~sessionOpen \/ pendingGen # gen
           skip == r = NoReq
                   \/ ~sessionOpen
                   \/ (CheckDiscarded /\ pendingDiscarded)
                   \/ (FenceGeneration /\ pendingGen # gen)
       IN IF skip
            THEN UNCHANGED statVars
          ELSE IF jobResult = "allowed"
            THEN /\ badCommit' = (badCommit \/ pendingDiscarded \/ stale)
                 /\ committed' = [committed EXCEPT ![r] = TRUE]
                 /\ replies' = [replies EXCEPT ![r] = @ + 1]
                 /\ lastReply' = [lastReply EXCEPT ![r] = "ok"]
                 /\ UNCHANGED <<reqCancelled, slotOverwrite>>
          ELSE IF jobResult = "refused"
            THEN /\ replies' = [replies EXCEPT ![r] = @ + 1]
                 /\ lastReply' = [lastReply EXCEPT ![r] = "refused"]
                 /\ UNCHANGED <<reqCancelled, committed, badCommit, slotOverwrite>>
            ELSE /\ replies' = [replies EXCEPT ![r] = @ + 1]
                 /\ lastReply' = [lastReply EXCEPT ![r] = "cancelled"]
                 /\ UNCHANGED <<reqCancelled, committed, badCommit, slotOverwrite>>
    /\ UNCHANGED <<nextReq, gen, sessionOpen, reader, wakePending>>

\* Reader handles $/cancel_request for the pending config hook (-32800).
CancelRequest ==
    /\ reader = "idle"
    /\ pendingReq # NoReq
    /\ ~pendingDiscarded
    /\ cancelFlag' = TRUE
    /\ pendingDiscarded' = TRUE
    /\ reqCancelled' = [reqCancelled EXCEPT ![pendingReq] = TRUE]
    /\ replies' = [replies EXCEPT ![pendingReq] = @ + 1]
    /\ lastReply' = [lastReply EXCEPT ![pendingReq] = "cancelled"]
    /\ UNCHANGED <<nextReq, gen, sessionOpen, reader, jobVars,
                   pendingReq, pendingGen, committed, badCommit, slotOverwrite>>

\* Reader handles session/close: bumps session_generation and discards pending hook.
CloseSession ==
    /\ reader = "idle"
    /\ sessionOpen
    /\ gen < MaxGen
    /\ sessionOpen' = FALSE
    /\ gen' = gen + 1
    /\ IF pendingReq # NoReq /\ ~pendingDiscarded /\ DiscardOnClose
         THEN /\ cancelFlag' = TRUE
              /\ pendingDiscarded' = TRUE
              /\ reqCancelled' = [reqCancelled EXCEPT ![pendingReq] = TRUE]
              /\ replies' = [replies EXCEPT ![pendingReq] = @ + 1]
              /\ lastReply' = [lastReply EXCEPT ![pendingReq] = "cancelled"]
              /\ UNCHANGED <<pendingReq, pendingGen, committed, badCommit, slotOverwrite>>
         ELSE UNCHANGED <<pendVars, statVars>>
    /\ UNCHANGED <<nextReq, reader, jobVars>>

\* Reader opens a new session after a close.
OpenSession ==
    /\ reader = "idle"
    /\ ~sessionOpen
    /\ sessionOpen' = TRUE
    /\ UNCHANGED <<nextReq, gen, reader, jobVars, pendVars, statVars>>

Next ==
    \/ SubmitConfig
    \/ WorkerStoreDone
    \/ WorkerSignalWake
    \/ ReaderWait
    \/ ReaderDrainWake
    \/ TakeEnded
    \/ CancelRequest
    \/ CloseSession
    \/ OpenSession

Spec == Init /\ [][Next]_vars

\* Single-slot job: a concurrent request never overwrites an active slot.
SingleSlot == ~slotOverwrite

\* Each configuration request receives at most one JSON-RPC response.
AtMostOneReply == \A r \in Reqs : replies[r] <= 1

\* No mutation commits for a discarded, closed-session, or stale-generation hook.
NoStaleCommit == ~badCommit

\* A cancelled request never commits its staged mutation.
NoCommitForCancelled == \A r \in Reqs : reqCancelled[r] => ~committed[r]

\* The reader never sleeps with a completed job whose wake byte was already lost.
NoLostWake == ~(reader = "waiting" /\ jobState = "done" /\ jobWakeSent /\ ~wakePending)

=============================================================================
