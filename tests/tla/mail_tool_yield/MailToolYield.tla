--------------------------- MODULE MailToolYield ---------------------------
(***************************************************************************)
(* MailToolYield: coalesced, non-interrupting shell-tool yield             *)
(* when joining `.child` mail (subagent reports and monitor events) waits  *)
(* behind a running shell tool.                                            *)
(*                                                                         *)
(* Models the state machine across:                                        *)
(*   - src/core/agent/worker_runtime.zig (`WorkerRuntime`:                 *)
(*       `tool_yield_requested`, `mail_yield_since_ms`,                    *)
(*       `armMailYieldIfReadyLocked`,                                      *)
(*       `mail_yield_since_ms.store(0, .seq_cst)`,                         *)
(*       `postMailWith`, `admitPrompt`, `admitActiveSteering`,             *)
(*       `popQueuedSteerForEdit`, `beginBatch`, `endBatch`,                *)
(*       `takeSessionTransitionHold`, `releaseSessionTransitionHold`,      *)
(*       `holdForParentSwitch`, `releaseParentSwitchHold`,                 *)
(*       `beginCompactionActivity`, `runCompactionActivity`,               *)
(*       `settleCompactionActivity`, `takeSteeringBoundaryIntoInner`,      *)
(*       `finishProcessing`, `pushOwnedEvent`)                             *)
(*   - src/core/execution/managed_execution.zig (`steerYieldDue`,          *)
(*       `default_steer_yield_grace_ms = 1_000`, `stepCapturedRun`)        *)
(*   - src/core/terminal/action_executor.zig (`execute` wait poll)         *)
(*   - src/tools/shell/shell.zig (TTY `.wait` `.cancelled` handling)       *)
(*                                                                         *)
(* Status: models the implemented state machine across the modules above.  *)
(*                                                                         *)
(* Core contract:                                                          *)
(*   1. Joining `.child` mail NEVER interrupts an in-flight model stream.  *)
(*   2. `tool_yield` (`WorkerRuntime.tool_yield_requested`) remains owned  *)
(*      exclusively by user/parent steering; `.child` mail never sets it,  *)
(*      and `popQueuedSteerForEdit` clears only `tool_yield`.              *)
(*   3. `mail_yield_since` (-1 when unset) is armed to `now` when          *)
(*      `active /\ phase = "tool" /\ batch_depth = 0 /\ ~switch_held       *)
(*       /\ queued_mail > 0` and was previously -1. Subsequent mail in     *)
(*      the same burst NEVER bumps an already-armed timestamp.             *)
(*   4. A shell wait yields for mail alone (`~UserYieldDue`) only once     *)
(*      BOTH `now - cmd_started >= Grace` AND                              *)
(*      `now - mail_yield_since >= Grace`, so quick commands finish and    *)
(*      bursts within `< Grace` coalesce without premature wake-ups.       *)
(*   5. User/parent steering (`UserYieldDue`) is independent of            *)
(*      `mail_yield_since` and is never delayed by an arriving mail burst. *)
(*   6. `mail_yield_since` is cleared on `HoldSwitch` (either              *)
(*      `takeSessionTransitionHold` or `holdForParentSwitch`),             *)
(*      `StartCompaction`, `TakeSteeringBoundary` (including `.cancelled`  *)
(*      when draining), `FinishProcessing`, and turn start. It is          *)
(*      re-armed on `StartTool`, `EndBatch` (when `batch_depth` hits 0),   *)
(*      `ReleaseSwitch` (when BOTH switch holds are clear), and            *)
(*      `EndCompaction` (`settleCompactionActivity`, when a tool boundary  *)
(*      is still active) if ready.                                         *)
(*      Like `tool_yield_requested` in `worker_runtime.zig`, `EndTool`     *)
(*      does not clear `mail_yield_since` on its own; `TakeSteeringBoundary`*)
(*      or a later clear handles it. (A single monotonic clock domain,     *)
(*      `io_mod.awakeMilliTimestamp`, must be shared by `worker_runtime`,  *)
(*      `managed_execution`, and `action_executor`.)                       *)
(*   7. On a TTY wait (`action_executor.execute`), seeing `YieldDue`       *)
(*      cancels the `.wait` RPC and remembers `tty_yielded_by_us = TRUE`   *)
(*      while waiting for the `.cancelled` completion (`BeginTtyYield` ->  *)
(*      `CompleteTtyYield`). If `HoldSwitch`, `StartCompaction`, or        *)
(*      `PopUserSteer` clears `mail_yield_since` or `tool_yield` during    *)
(*      that window, completion checks `tty_yielded_by_us` rather than     *)
(*      re-reading those flags, so the TTY session is never killed on a    *)
(*      yield (`NoTtyKilledOnYield`).                                      *)
(*                                                                         *)
(* Bug plants one pre-change behavior or defect; check.sh requires each    *)
(* named rule to catch it:                                                 *)
(*   today_no_mail_yield      fx before the change (never arms mail yield) *)
(*   bump_on_burst            2nd mail overwrites `mail_yield_since`       *)
(*   interrupt_on_mail        PostMail interrupts generation phase         *)
(*   skip_mail_grace          MailYieldDue omits `now - mail_yield_since`  *)
(*   skip_cmd_grace           MailYieldDue omits `now - cmd_started`       *)
(*   pop_clears_mail_yield    PopUserSteer clears `mail_yield_since`       *)
(*   no_rearm_end_batch       EndBatch skips re-arming at depth 0          *)
(*   no_rearm_release_switch  ReleaseSwitch skips re-arming                *)
(*   no_arm_start_tool        StartTool skips arming already-queued mail   *)
(*   arm_in_batch             arms while `batch_depth > 0`                 *)
(*   no_clear_on_hold         HoldSwitch leaves `mail_yield_since` armed   *)
(*   no_clear_on_compact      StartCompaction leaves `mail_yield_since`    *)
(*   no_clear_on_drain        TakeSteeringBoundary omits clear             *)
(*   no_clear_on_finish       FinishProcessing omits clear                 *)
(*   delay_user_by_mail       UserYieldDue waits for mail burst grace      *)
(*   mail_sets_tool_yield     PostMail sets user/parent `tool_yield`       *)
(*   tty_reread_on_cancel     CompleteTtyYield re-reads flags on cancel    *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxTime,   \* logical clock upper bound (now \in 0..MaxTime)
    Grace,     \* grace window in ticks (models default_steer_yield_grace_ms)
    MaxMail,   \* max queued joining .child mail (reports + monitor events)
    MaxBatch,  \* max beginBatch nesting depth
    Bug

Bugs == {
    "none",
    "today_no_mail_yield",
    "bump_on_burst",
    "interrupt_on_mail",
    "skip_mail_grace",
    "skip_cmd_grace",
    "pop_clears_mail_yield",
    "no_rearm_end_batch",
    "no_rearm_release_switch",
    "no_arm_start_tool",
    "arm_in_batch",
    "no_clear_on_hold",
    "no_clear_on_compact",
    "no_clear_on_drain",
    "no_clear_on_finish",
    "delay_user_by_mail",
    "mail_sets_tool_yield",
    "tty_reread_on_cancel"
}

ASSUME /\ MaxTime \in 1..12
       /\ Grace \in 1..6
       /\ Grace <= MaxTime
       /\ MaxMail \in 1..5
       /\ MaxBatch \in 1..4
       /\ Bug \in Bugs

Phases == {"idle", "gen", "tool", "compact"}
OptTime == -1..MaxTime

VARIABLES
    active,                       \* worker_processing /\ active_turn_id /= 0
    phase,                        \* "idle", "gen", "tool", or "compact"
    batch_depth,                  \* beginBatch nesting depth (0..MaxBatch)
    switch_held,                  \* switchHeldLocked()
    queued_user,                  \* joining user/parent steering prompt queued
    queued_mail,                  \* count of joining .child mail queued
    tool_yield,                   \* WorkerRuntime.tool_yield_requested (user/parent only)
    mail_yield_since,             \* -1 = unset; >= 0 = first-mail arm timestamp
    cmd_started,                  \* -1 when phase /= "tool", else shell wait start tick
    now,                          \* logical clock (0..MaxTime)
    interrupted,                  \* model generation stream interrupted
    mail_only_interrupted,        \* ghost: PostMail ever set interrupted
    yielded,                      \* active/recent shell wait returned early running
    last_mail_yield_at,           \* ghost: now at last mail-only ShellYield
    last_mail_since_when_yielded, \* ghost: mail_yield_since at last mail-only ShellYield
    mail_yield_grace_ok,          \* ghost: every mail-only ShellYield met both graces
    armed_in_batch,               \* ghost: mail_yield_since changed -1 -> >=0 while batched
    tty_yield_cancelling,         \* TTY .wait RPC cancel sent, awaiting .cancelled reply
    tty_yielded_by_us,            \* latched TRUE when BeginTtyYield sent the cancel
    tty_killed                    \* ghost: TTY wait failed/killed instead of yielding

vars == <<active, phase, batch_depth, switch_held, queued_user, queued_mail,
          tool_yield, mail_yield_since, cmd_started, now, interrupted,
          mail_only_interrupted, yielded, last_mail_yield_at,
          last_mail_since_when_yielded, mail_yield_grace_ok, armed_in_batch,
          tty_yield_cancelling, tty_yielded_by_us, tty_killed>>

\* Pure yield-due predicates (managed_execution.zig / action_executor.zig).
UserYieldDue ==
    /\ tool_yield
    /\ cmd_started >= 0
    /\ now - cmd_started >= Grace
    /\ IF Bug = "delay_user_by_mail"
       THEN mail_yield_since = -1 \/ now - mail_yield_since >= Grace
       ELSE TRUE

MailYieldDue ==
    /\ mail_yield_since >= 0
    /\ cmd_started >= 0
    /\ (Bug = "skip_cmd_grace" \/ now - cmd_started >= Grace)
    /\ (Bug = "skip_mail_grace" \/ now - mail_yield_since >= Grace)

YieldDue == UserYieldDue \/ MailYieldDue

\* Pure helper representing armMailYieldIfReadyLocked.
MailYieldReady(act, ph, bd, held, qm) ==
    /\ act
    /\ ph = "tool"
    /\ (bd = 0 \/ Bug = "arm_in_batch")
    /\ ~held
    /\ qm > 0

ArmMailYield(act, ph, bd, held, qm, cur, t) ==
    IF Bug = "today_no_mail_yield" THEN cur
    ELSE IF MailYieldReady(act, ph, bd, held, qm)
         THEN IF cur = -1 \/ Bug = "bump_on_burst" THEN t ELSE cur
         ELSE cur

NextArmedInBatch(bd, old_since, new_since) ==
    armed_in_batch \/ (bd > 0 /\ old_since = -1 /\ new_since >= 0)

TypeOK ==
    /\ active \in BOOLEAN
    /\ phase \in Phases
    /\ (phase = "idle") <=> ~active
    /\ (phase = "tool") <=> (cmd_started >= 0)
    /\ batch_depth \in 0..MaxBatch
    /\ switch_held \in BOOLEAN
    /\ queued_user \in BOOLEAN
    /\ queued_mail \in 0..MaxMail
    /\ tool_yield \in BOOLEAN
    /\ mail_yield_since \in OptTime
    /\ cmd_started \in OptTime
    /\ now \in 0..MaxTime
    /\ interrupted \in BOOLEAN
    /\ mail_only_interrupted \in BOOLEAN
    /\ yielded \in BOOLEAN
    /\ last_mail_yield_at \in OptTime
    /\ last_mail_since_when_yielded \in OptTime
    /\ mail_yield_grace_ok \in BOOLEAN
    /\ armed_in_batch \in BOOLEAN
    /\ tty_yield_cancelling \in BOOLEAN
    /\ tty_yielded_by_us \in BOOLEAN
    /\ tty_yield_cancelling => (active /\ phase \in {"tool", "compact"})
    /\ tty_yielded_by_us <=> tty_yield_cancelling
    /\ tty_killed \in BOOLEAN

Init ==
    /\ active = FALSE
    /\ phase = "idle"
    /\ batch_depth = 0
    /\ switch_held = FALSE
    /\ queued_user = FALSE
    /\ queued_mail = 0
    /\ tool_yield = FALSE
    /\ mail_yield_since = -1
    /\ cmd_started = -1
    /\ now = 0
    /\ interrupted = FALSE
    /\ mail_only_interrupted = FALSE
    /\ yielded = FALSE
    /\ last_mail_yield_at = -1
    /\ last_mail_since_when_yielded = -1
    /\ mail_yield_grace_ok = TRUE
    /\ armed_in_batch = FALSE
    /\ tty_yield_cancelling = FALSE
    /\ tty_yielded_by_us = FALSE
    /\ tty_killed = FALSE

\* ---- Actions ----

\* Begins a turn (takeNextPromptLocked / takeQueuedPromptForTurn / beginDirectProcessing).
StartTurn ==
    /\ ~active
    /\ phase = "idle"
    /\ active' = TRUE
    /\ phase' = "gen"
    /\ queued_user' = FALSE
    /\ queued_mail' = 0
    /\ tool_yield' = FALSE
    /\ mail_yield_since' = -1
    /\ cmd_started' = -1
    /\ interrupted' = FALSE
    /\ yielded' = FALSE
    /\ UNCHANGED <<batch_depth, switch_held, now, mail_only_interrupted,
                   last_mail_yield_at, last_mail_since_when_yielded,
                   mail_yield_grace_ok, armed_in_batch, tty_yield_cancelling,
                   tty_yielded_by_us, tty_killed>>

\* Enters the active tool phase and starts a shell wait at `now`.
StartTool ==
    /\ active
    /\ phase = "gen"
    /\ LET next_since ==
               IF Bug = "no_arm_start_tool" THEN mail_yield_since
               ELSE ArmMailYield(TRUE, "tool", batch_depth, switch_held,
                                 queued_mail, mail_yield_since, now)
       IN /\ phase' = "tool"
          /\ cmd_started' = now
          /\ yielded' = FALSE
          /\ mail_yield_since' = next_since
          /\ armed_in_batch' = NextArmedInBatch(batch_depth, mail_yield_since, next_since)
    /\ UNCHANGED <<active, batch_depth, switch_held, queued_user, queued_mail,
                   tool_yield, now, interrupted, mail_only_interrupted,
                   last_mail_yield_at, last_mail_since_when_yielded,
                   mail_yield_grace_ok, tty_yield_cancelling,
                   tty_yielded_by_us, tty_killed>>

\* Active tool wait finishes on its own (or at yield_time_ms ceiling).
\* Matches worker_runtime.zig: EndTool leaves tool_yield and mail_yield_since
\* for TakeSteeringBoundary / StartCompaction / HoldSwitch / FinishProcessing.
EndTool ==
    /\ active
    /\ phase = "tool"
    /\ ~tty_yield_cancelling
    /\ phase' = "gen"
    /\ cmd_started' = -1
    /\ UNCHANGED <<active, batch_depth, switch_held, queued_user, queued_mail,
                   tool_yield, mail_yield_since, now, interrupted,
                   mail_only_interrupted, yielded, last_mail_yield_at,
                   last_mail_since_when_yielded, mail_yield_grace_ok,
                   armed_in_batch, tty_yield_cancelling, tty_yielded_by_us,
                   tty_killed>>

\* Active shell wait yields early with state="running" (command keeps running).
ShellYield ==
    /\ active
    /\ phase = "tool"
    /\ ~tty_yield_cancelling
    /\ YieldDue
    /\ LET mail_only == ~UserYieldDue
           both_graces == /\ mail_yield_since >= 0
                          /\ cmd_started >= 0
                          /\ now - mail_yield_since >= Grace
                          /\ now - cmd_started >= Grace
       IN /\ phase' = "gen"
          /\ cmd_started' = -1
          /\ yielded' = TRUE
          /\ last_mail_yield_at' = IF mail_only THEN now ELSE last_mail_yield_at
          /\ last_mail_since_when_yielded' = IF mail_only THEN mail_yield_since
                                             ELSE last_mail_since_when_yielded
          /\ mail_yield_grace_ok' = IF mail_only THEN (mail_yield_grace_ok /\ both_graces)
                                    ELSE mail_yield_grace_ok
    /\ UNCHANGED <<active, batch_depth, switch_held, queued_user, queued_mail,
                   tool_yield, mail_yield_since, now, interrupted,
                   mail_only_interrupted, armed_in_batch, tty_yield_cancelling,
                   tty_yielded_by_us, tty_killed>>

\* TTY wait (action_executor.execute) sees YieldDue, cancels the in-flight
\* `.wait` RPC, and remembers tty_yielded_by_us = TRUE while waiting for the
\* `.cancelled` completion. HoldSwitch, StartCompaction, or PopUserSteer may
\* interleave during this window and clear mail_yield_since or tool_yield.
BeginTtyYield ==
    /\ active
    /\ phase = "tool"
    /\ ~tty_yield_cancelling
    /\ YieldDue
    /\ LET mail_only == ~UserYieldDue
           both_graces == /\ mail_yield_since >= 0
                          /\ cmd_started >= 0
                          /\ now - mail_yield_since >= Grace
                          /\ now - cmd_started >= Grace
       IN /\ tty_yield_cancelling' = TRUE
          /\ tty_yielded_by_us' = TRUE
          /\ mail_yield_grace_ok' = IF mail_only THEN (mail_yield_grace_ok /\ both_graces)
                                    ELSE mail_yield_grace_ok
    /\ UNCHANGED <<active, phase, batch_depth, switch_held, queued_user,
                   queued_mail, tool_yield, mail_yield_since, cmd_started, now,
                   interrupted, mail_only_interrupted, yielded,
                   last_mail_yield_at, last_mail_since_when_yielded,
                   armed_in_batch, tty_killed>>

\* TTY `.wait` RPC returns `.cancelled`. The correct implementation trusts the
\* latched tty_yielded_by_us flag and yields cleanly; the buggy mutant re-reads
\* mail_yield_since and tool_yield and fails/kills the wait if cleared.
CompleteTtyYield ==
    /\ active
    /\ tty_yield_cancelling
    /\ phase \in {"tool", "compact"}
    /\ LET is_yield ==
               IF Bug = "tty_reread_on_cancel"
               THEN mail_yield_since >= 0 \/ tool_yield
               ELSE tty_yielded_by_us
       IN /\ phase' = IF phase = "tool" THEN "gen" ELSE phase
          /\ cmd_started' = -1
          /\ yielded' = IF is_yield THEN TRUE ELSE yielded
          /\ tty_yield_cancelling' = FALSE
          /\ tty_yielded_by_us' = FALSE
          /\ tty_killed' = IF is_yield THEN tty_killed ELSE TRUE
    /\ UNCHANGED <<active, batch_depth, switch_held, queued_user, queued_mail,
                   tool_yield, mail_yield_since, now, interrupted,
                   mail_only_interrupted, last_mail_yield_at,
                   last_mail_since_when_yielded, mail_yield_grace_ok,
                   armed_in_batch>>

\* Starts a compaction (standalone from idle, or mid-turn from gen/tool).
StartCompaction ==
    /\ phase \in {"idle", "gen", "tool"}
    /\ active' = TRUE
    /\ phase' = "compact"
    /\ cmd_started' = -1
    /\ mail_yield_since' = IF Bug = "no_clear_on_compact" THEN mail_yield_since ELSE -1
    /\ tool_yield' = IF phase = "idle" THEN FALSE ELSE tool_yield
    /\ interrupted' = IF phase = "idle" THEN FALSE ELSE interrupted
    /\ yielded' = IF phase = "idle" THEN FALSE ELSE yielded
    /\ UNCHANGED <<batch_depth, switch_held, queued_user, queued_mail, now,
                   mail_only_interrupted, last_mail_yield_at,
                   last_mail_since_when_yielded, mail_yield_grace_ok,
                   armed_in_batch, tty_yield_cancelling, tty_yielded_by_us,
                   tty_killed>>

\* Finishes a mid-turn compaction, returning to generation.
\* Matches worker_runtime.zig: settleCompactionActivity calls
\* armMailYieldIfReadyLocked (a no-op here since phase returns to "gen", and
\* re-arms in Zig when a tool boundary is still active).
EndCompaction ==
    /\ active
    /\ phase = "compact"
    /\ ~tty_yield_cancelling
    /\ phase' = "gen"
    /\ UNCHANGED <<active, batch_depth, switch_held, queued_user, queued_mail,
                   tool_yield, mail_yield_since, cmd_started, now, interrupted,
                   mail_only_interrupted, yielded, last_mail_yield_at,
                   last_mail_since_when_yielded, mail_yield_grace_ok,
                   armed_in_batch, tty_yield_cancelling, tty_yielded_by_us,
                   tty_killed>>

BeginBatch ==
    /\ batch_depth < MaxBatch
    /\ batch_depth' = batch_depth + 1
    /\ UNCHANGED <<active, phase, switch_held, queued_user, queued_mail,
                   tool_yield, mail_yield_since, cmd_started, now, interrupted,
                   mail_only_interrupted, yielded, last_mail_yield_at,
                   last_mail_since_when_yielded, mail_yield_grace_ok,
                   armed_in_batch, tty_yield_cancelling, tty_yielded_by_us,
                   tty_killed>>

EndBatch ==
    /\ batch_depth > 0
    /\ LET next_bd == batch_depth - 1
           next_since ==
               IF next_bd = 0 /\ Bug /= "no_rearm_end_batch"
               THEN ArmMailYield(active, phase, 0, switch_held,
                                 queued_mail, mail_yield_since, now)
               ELSE mail_yield_since
       IN /\ batch_depth' = next_bd
          /\ mail_yield_since' = next_since
          /\ armed_in_batch' = NextArmedInBatch(next_bd, mail_yield_since, next_since)
    /\ UNCHANGED <<active, phase, switch_held, queued_user, queued_mail,
                   tool_yield, cmd_started, now, interrupted,
                   mail_only_interrupted, yielded, last_mail_yield_at,
                   last_mail_since_when_yielded, mail_yield_grace_ok,
                   tty_yield_cancelling, tty_yielded_by_us, tty_killed>>

\* Acquires either session_transition_held or parent_switch_held.
\* Clears mail_yield_since so a tool cannot yield while switch_held blocks
\* TakeSteeringBoundary; leaves tool_yield untouched (matching today's code).
HoldSwitch ==
    /\ ~switch_held
    /\ switch_held' = TRUE
    /\ mail_yield_since' = IF Bug = "no_clear_on_hold" THEN mail_yield_since ELSE -1
    /\ UNCHANGED <<active, phase, batch_depth, queued_user, queued_mail,
                   tool_yield, cmd_started, now, interrupted,
                   mail_only_interrupted, yielded, last_mail_yield_at,
                   last_mail_since_when_yielded, mail_yield_grace_ok,
                   armed_in_batch, tty_yield_cancelling, tty_yielded_by_us,
                   tty_killed>>

\* Releases the last active switch hold (both session_transition_held and
\* parent_switch_held are now false), re-arming mail_yield_since if ready.
ReleaseSwitch ==
    /\ switch_held
    /\ LET next_since ==
               IF Bug = "no_rearm_release_switch" THEN mail_yield_since
               ELSE ArmMailYield(active, phase, batch_depth, FALSE,
                                 queued_mail, mail_yield_since, now)
       IN /\ switch_held' = FALSE
          /\ mail_yield_since' = next_since
          /\ armed_in_batch' = NextArmedInBatch(batch_depth, mail_yield_since, next_since)
    /\ UNCHANGED <<active, phase, batch_depth, queued_user, queued_mail,
                   tool_yield, cmd_started, now, interrupted,
                   mail_only_interrupted, yielded, last_mail_yield_at,
                   last_mail_since_when_yielded, mail_yield_grace_ok,
                   tty_yield_cancelling, tty_yielded_by_us, tty_killed>>

\* Posts joining .child mail (postMailWith). When idle, mail queues as
\* .continuation rather than joining (modeled as no-op on joining state).
PostMail ==
    IF active THEN
        /\ queued_mail < MaxMail
        /\ LET next_qm == queued_mail + 1
               next_since == ArmMailYield(TRUE, phase, batch_depth, switch_held,
                                          next_qm, mail_yield_since, now)
               do_interrupt == Bug = "interrupt_on_mail" /\ phase = "gen"
           IN /\ queued_mail' = next_qm
              /\ mail_yield_since' = next_since
              /\ armed_in_batch' = NextArmedInBatch(batch_depth, mail_yield_since, next_since)
              /\ tool_yield' = IF Bug = "mail_sets_tool_yield" /\ phase = "tool"
                               THEN TRUE ELSE tool_yield
              /\ interrupted' = IF do_interrupt THEN TRUE ELSE interrupted
              /\ mail_only_interrupted' = IF do_interrupt THEN TRUE ELSE mail_only_interrupted
        /\ UNCHANGED <<active, phase, batch_depth, switch_held, queued_user,
                       cmd_started, now, yielded, last_mail_yield_at,
                       last_mail_since_when_yielded, mail_yield_grace_ok,
                       tty_yield_cancelling, tty_yielded_by_us, tty_killed>>
    ELSE
        /\ UNCHANGED vars

\* Admits user/parent steering (admitPrompt / admitActiveSteering).
\* Matches worker_runtime.zig:3003-3027 and :2336-2342: neither switch_held
\* nor batch_depth gates tool_yield or interruptForSteeringLocked today.
AdmitUserSteer ==
    /\ active
    /\ ~queued_user
    /\ queued_user' = TRUE
    /\ interrupted' = IF phase = "gen" THEN TRUE ELSE interrupted
    /\ tool_yield' = IF phase = "tool" THEN TRUE ELSE tool_yield
    /\ UNCHANGED <<active, phase, batch_depth, switch_held, queued_mail,
                   mail_yield_since, cmd_started, now, mail_only_interrupted,
                   yielded, last_mail_yield_at, last_mail_since_when_yielded,
                   mail_yield_grace_ok, armed_in_batch, tty_yield_cancelling,
                   tty_yielded_by_us, tty_killed>>

\* Retracts a queued user steer for editing (popQueuedSteerForEdit:4083).
\* Clears tool_yield only; NEVER clears mail_yield_since.
PopUserSteer ==
    /\ active
    /\ queued_user
    /\ phase \in {"tool", "compact"}
    /\ ~interrupted
    /\ queued_user' = FALSE
    /\ tool_yield' = FALSE
    /\ mail_yield_since' = IF Bug = "pop_clears_mail_yield" THEN -1 ELSE mail_yield_since
    /\ UNCHANGED <<active, phase, batch_depth, switch_held, queued_mail,
                   cmd_started, now, interrupted, mail_only_interrupted,
                   yielded, last_mail_yield_at, last_mail_since_when_yielded,
                   mail_yield_grace_ok, armed_in_batch, tty_yield_cancelling,
                   tty_yielded_by_us, tty_killed>>

\* Drains all joining user/parent steering and .child mail at a boundary
\* (takeSteeringBoundaryIntoInner: .model, .finalizing, and .cancelled).
TakeSteeringBoundary ==
    /\ active
    /\ phase = "gen"
    /\ ~switch_held
    /\ (queued_user \/ queued_mail > 0)
    /\ queued_user' = FALSE
    /\ queued_mail' = 0
    /\ tool_yield' = FALSE
    /\ mail_yield_since' = IF Bug = "no_clear_on_drain" THEN mail_yield_since ELSE -1
    /\ interrupted' = FALSE
    /\ UNCHANGED <<active, phase, batch_depth, switch_held, cmd_started, now,
                   mail_only_interrupted, yielded, last_mail_yield_at,
                   last_mail_since_when_yielded, mail_yield_grace_ok,
                   armed_in_batch, tty_yield_cancelling, tty_yielded_by_us,
                   tty_killed>>

\* Ends the active turn (finishProcessing:4353). Any remaining joining
\* prompts are deferred to .continuation, leaving 0 joining prompts.
FinishProcessing ==
    /\ active
    /\ phase /= "tool"
    /\ ~tty_yield_cancelling
    /\ active' = FALSE
    /\ phase' = "idle"
    /\ queued_user' = FALSE
    /\ queued_mail' = 0
    /\ tool_yield' = FALSE
    /\ mail_yield_since' = IF Bug = "no_clear_on_finish" THEN mail_yield_since ELSE -1
    /\ cmd_started' = -1
    /\ interrupted' = FALSE
    /\ yielded' = FALSE
    /\ UNCHANGED <<batch_depth, switch_held, now, mail_only_interrupted,
                   last_mail_yield_at, last_mail_since_when_yielded,
                   mail_yield_grace_ok, armed_in_batch, tty_yield_cancelling,
                   tty_yielded_by_us, tty_killed>>

Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<active, phase, batch_depth, switch_held, queued_user,
                   queued_mail, tool_yield, mail_yield_since, cmd_started,
                   interrupted, mail_only_interrupted, yielded,
                   last_mail_yield_at, last_mail_since_when_yielded,
                   mail_yield_grace_ok, armed_in_batch, tty_yield_cancelling,
                   tty_yielded_by_us, tty_killed>>

Next ==
    \/ StartTurn
    \/ StartTool
    \/ EndTool
    \/ ShellYield
    \/ BeginTtyYield
    \/ CompleteTtyYield
    \/ StartCompaction
    \/ EndCompaction
    \/ BeginBatch
    \/ EndBatch
    \/ HoldSwitch
    \/ ReleaseSwitch
    \/ PostMail
    \/ AdmitUserSteer
    \/ PopUserSteer
    \/ TakeSteeringBoundary
    \/ FinishProcessing
    \/ Tick

Spec == Init /\ [][Next]_vars

\* ---- Invariants & Action Properties ----

NoInterruptOnMail ==
    ~mail_only_interrupted

NoLostMailYield ==
    (active /\ phase = "tool" /\ batch_depth = 0 /\ ~switch_held /\ queued_mail > 0)
        => (mail_yield_since >= 0)

NoMailYieldWithoutMail ==
    (mail_yield_since >= 0) => (active /\ queued_mail > 0)

NoMailYieldWhileHeldOrCompactingOrIdle ==
    (switch_held \/ phase = "compact" \/ ~active) => (mail_yield_since = -1)

BurstNotBumped ==
    (mail_yield_since >= 0) => (mail_yield_since <= now)

\* Action property: an already-armed mail_yield_since never shifts without
\* first being cleared to -1 (catches bumping on subsequent mail in a burst).
MailYieldSinceStable ==
    [][(mail_yield_since >= 0 /\ mail_yield_since' >= 0)
        => (mail_yield_since' = mail_yield_since)]_vars

MailYieldRespectsGrace ==
    /\ mail_yield_grace_ok
    /\ (last_mail_yield_at >= 0) =>
           /\ last_mail_since_when_yielded >= 0
           /\ last_mail_yield_at - last_mail_since_when_yielded >= Grace

UserSteerNotDelayedByMailBatch ==
    (tool_yield /\ cmd_started >= 0 /\ now - cmd_started >= Grace) => YieldDue

YieldClearsWhenInactive ==
    ~active => (~tool_yield /\ mail_yield_since = -1)

NoYieldInsideBatch ==
    ~armed_in_batch

ToolYieldOnlyForUser ==
    tool_yield => (active /\ queued_user)

NoTtyKilledOnYield ==
    ~tty_killed

=============================================================================
