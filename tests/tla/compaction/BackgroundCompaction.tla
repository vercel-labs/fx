------------------------- MODULE BackgroundCompaction -------------------------
(***************************************************************************)
(* STATUS: Production code is NOT landed yet.                              *)
(*                                                                         *)
(* Background compaction lifecycle for one detailed fx session sharing a   *)
(* process-wide concurrency cap with other sessions (modeled via           *)
(* `otherActiveJobs` plus unfinished `leftJobs`).                          *)
(*                                                                         *)
(* While a turn is open and at least two completed raw turns sit after the *)
(* latest compaction summary, fx may snapshot only completed turns (never  *)
(* the open turn) and start one background compaction job once the soft    *)
(* threshold is reached (modeled as an optional launch when                *)
(* `rawTurns >= SoftThreshold`). Each compaction folds one completed-turn  *)
(* block (`CutTurns = 1`), keeping the remaining completed turns and every *)
(* post-snapshot completed turn. There is no second total-byte cap; only   *)
(* the per-session single-job slot and the process-wide `MaxJobs` cap      *)
(* (4 in production), which includes cancelled/abandoned `leftJobs` until  *)
(* both `LeftJobFinish` and `ReapLeft` complete (RULES D7).                *)
(*                                                                         *)
(* Retries and permanent blocks (RULES D3, RULES D4):                      *)
(*   - Transient failures (429 / 5xx / transport) have NO `MaxAttempts`    *)
(*     cap. `backoffStage` advances through `0..MaxStage` (modeling        *)
(*     1, 2, 4, 8, 16, 30, 60, 120, 240, 300 s, then 300 s forever) and    *)
(*     waits until `BackoffTick` sets `backoffReady = TRUE`.               *)
(*   - Auth/quota permanent failures (401 / 403 / quota) set               *)
(*     `blockedAuth = TRUE` at `blockedAuthConfig = configVer`. They never *)
(*     retry until `configVer` changes (provider, model, team, or          *)
(*     credential) OR a successful compaction advances `compactionCount`.  *)
(*     A normal user turn does NOT clear `blockedAuth`.                    *)
(*   - Other permanent failures (400 / 413 / non-latching save failure)    *)
(*     set `blockedPerm = TRUE` and never retry until `compactionCount`    *)
(*     advances; a config change alone does NOT clear `blockedPerm`.       *)
(*                                                                         *)
(* Save failures at splice (RULES H1, RULES D1):                           *)
(*   - `SpliceSaveFailNonLatching` (e.g., `TooLarge` / `NoSpaceLeft` on    *)
(*     `putBlob` while the session is healthy) leaves history unchanged,   *)
(*     discards the job, records the failure in live Ctrl+O, persisted     *)
(*     Ctrl+O, and `/trace`, sets `blockedPerm = TRUE`, and keeps the      *)
(*     session writable (`sessionLatched = FALSE`).                        *)
(*   - `SpliceSaveFailUncertain` (`SessionPersistenceUncertain` on         *)
(*     `commitCompaction` or an already-latched `putBlob`) latches         *)
(*     `sessionLatched = TRUE`, shows the main error                       *)
(*     (`showedUncertainError = TRUE`), transitions `turnState` to         *)
(*     `"stopped"` (blocking any new turn or normal message), leaves       *)
(*     history unchanged, and records the failure in live Ctrl+O,          *)
(*     persisted Ctrl+O, and `/trace`.                                     *)
(*                                                                         *)
(* Between-turn completion and instant quit (RULES P2, RULES D7, RULES D9):*)
(*   - `EndTurn` leaves a running or ready job alive across `open -> idle` *)
(*     for persistent sessions.                                            *)
(*   - `JobFinishBetweenTurns` fires while `turnState = "idle"`, moving    *)
(*     `jobState` to `"ready"`, `"failed_retry"`, `"failed_auth"`, or      *)
(*     `"failed_perm"` and setting `pendingBetweenTurn = TRUE` without     *)
(*     touching history, `committedRecords`, persisted Ctrl+O, or live     *)
(*     Ctrl+O.                                                             *)
(*   - On the next `StartTurn`, `DrainBetweenTurn` flushes                 *)
(*     `pendingBetweenTurn` to persisted and live Ctrl+O before            *)
(*     `SaveStepZero` (`stepZeroSaved` stays `FALSE` until drained).       *)
(*   - `CloseOrQuit` completes in one atomic step from `"open"`, `"idle"`, *)
(*     or a latched `"stopped"` state with zero wait, even if a job is     *)
(*     running or `~backoffReady` (covering `fx ask` exiting during a      *)
(*     retry wait). If a job is running, a `"cancelled"` row is written to *)
(*     live Ctrl+O (and to persisted Ctrl+O iff `turnState = "open"`)      *)
(*     before moving the job into `leftJobs` with an explicit owner. If    *)
(*     closing from `"idle"` while `pendingBetweenTurn = TRUE`, fx writes  *)
(*     to live Ctrl+O only and never to persisted Ctrl+O.                  *)
(*                                                                         *)
(* Usage attribution and hard-limit sync:                                  *)
(*   - `lastUsage` carries `jobSnapConfig` (never current `configVer`) and *)
(*     is emitted only when `hasReceipt = TRUE`.                           *)
(*   - `HardLimitSync` cancels any running background job without waiting  *)
(*     (moving it to `leftJobs` with an owner), discards any ready job,    *)
(*     runs synchronous compaction, increments `compactionCount`, and      *)
(*     resets backoff and both permanent blocks.                           *)
(*                                                                         *)
(* Invariants:                                                             *)
(*   TypeOK                         every state variable stays well-typed  *)
(*   SingleJobPerSession            at most one running job per session    *)
(*   NoStaleSplice                  no splice commits a stale snapshot     *)
(*   NoLostPostSnapshotTurns        turns finished after snapshot survive  *)
(*   KeptTurnsParity                stored `keptTurns` matches splice cut  *)
(*   SaveBeforeSwap                 history prefix swaps only after save   *)
(*   NoWriteOutsideSplice           no compaction record written outside   *)
(*                                  splice or hard-limit sync              *)
(*   NoContinueWhenSessionLatched   latched session stops; no new turn     *)
(*   UncertainShowsMainError        latched session shows main error       *)
(*   RetryStageBounded              backoff stage stays in `0..MaxStage`   *)
(*   NoRetryBeforeBackoff           no retry launches while waiting        *)
(*   NoRetryOnAuthWithoutReset      auth block waits for config or sync    *)
(*   NoRetryOnPermWithoutCompaction perm block waits for compaction        *)
(*   QuitNeverWaitsAndLogsCancel    atomic quit, cancel row before         *)
(*                                  handoff, single owner on `leftJobs`    *)
(*   BetweenTurnNoDiskWrite         no disk write while idle; drained      *)
(*                                  before step-0 save; no dropped record  *)
(*   UsageUsesSnapshotConfig        usage tagged with snapshot config and  *)
(*                                  requires a provider receipt            *)
(*   ProcessCapRespected            `activeJobs <= MaxJobs`, including     *)
(*                                  unfinished and unreaped `leftJobs`     *)
(*                                                                         *)
(* Reachability witnesses (each MUST be violated by `Mode = "design"`):    *)
(*   WitnessNoRetrySucceeds         transient fail -> backoff -> splice    *)
(*   WitnessNoRetryAtCap            reaches `MaxStage` and keeps retrying  *)
(*                                  (`retryCount > MaxStage + 1`)          *)
(*   WitnessNoAuthLiftedBySync      auth block cleared by sync compaction  *)
(*                                  without changing `configVer`           *)
(*   WitnessNoQuitMidJob            quit while running from open or idle   *)
(*   WitnessNoQuitDuringBackoff     quit while `~backoffReady`             *)
(*   WitnessNoBetweenTurnSplice     idle finish drained and spliced later  *)
(*   WitnessNoUncertainStops        uncertain save latches and stops chat  *)
(*                                                                         *)
(* Planted defects selected by `Mode` (each breaks its named invariant):   *)
(*   stale_splice                   skips staleness check on splice        *)
(*                                  -> NoStaleSplice                       *)
(*   lost_turns                     truncates history to snapshot end      *)
(*                                  -> NoLostPostSnapshotTurns             *)
(*   write_outside_splice           writes record when job finishes ready  *)
(*                                  -> NoWriteOutsideSplice                *)
(*   stale_kept_turns               writes snapshot-time `keptTurns`       *)
(*                                  -> KeptTurnsParity                     *)
(*   swap_on_save_fail              swaps prefix even when save fails      *)
(*                                  -> SaveBeforeSwap                      *)
(*   chat_continues_after_uncertain allows `StartTurn` while latched       *)
(*                                  -> NoContinueWhenSessionLatched        *)
(*   uncertain_quiet                omits main error on uncertain save     *)
(*                                  -> UncertainShowsMainError             *)
(*   retry_ignores_backoff          launches retry while `~backoffReady`   *)
(*                                  -> NoRetryBeforeBackoff                *)
(*   retry_exceeds_cap              does not cap `backoffStage` at         *)
(*                                  `MaxStage` -> RetryStageBounded        *)
(*   auth_resets_on_turn            clears `blockedAuth` on `StartTurn`    *)
(*                                  -> NoRetryOnAuthWithoutReset           *)
(*   perm_resets_on_config          clears `blockedPerm` on `ChangeConfig` *)
(*                                  -> NoRetryOnPermWithoutCompaction      *)
(*   quit_no_cancel_row             omits cancel row when quitting running *)
(*                                  -> QuitNeverWaitsAndLogsCancel         *)
(*   quit_drops_owner               moves job to `leftJobs` without owner  *)
(*                                  -> QuitNeverWaitsAndLogsCancel         *)
(*   between_turn_writes_disk       writes persisted Ctrl+O while idle     *)
(*                                  -> BetweenTurnNoDiskWrite              *)
(*   between_turn_drops_record      drains without recording Ctrl+O row    *)
(*                                  -> BetweenTurnNoDiskWrite              *)
(*   usage_uses_current             tags usage with current `configVer`    *)
(*                                  -> UsageUsesSnapshotConfig             *)
(*   cap_excludes_left_jobs         omits `leftJobs` from cap check        *)
(*                                  -> ProcessCapRespected                 *)
(*                                                                         *)
(* Code anchors (existing integration points; background runner not yet    *)
(* landed):                                                                *)
(*   src/core/compactor/compactor.zig        (`removed_turn_count`,        *)
(*                                            `kept_turns`)                *)
(*   src/core/compactor/checkpoint.zig       (`kept_turns`)                *)
(*   src/core/compactor/window.zig           (`Headway`)                   *)
(*   src/core/compactor/records.zig          (compaction record writes)    *)
(*   src/core/compactor/summarize.zig        (summary generation)          *)
(*   src/core/compactor/trace.zig            (compaction `/trace` events)  *)
(*   src/core/output/compaction_activity.zig (`Feedback`, `Publication`,   *)
(*                                            `Outcome.cancelled`)         *)
(*   src/core/agent/runtime/orchestrator.zig (`persistPromptAtStart`,      *)
(*                                            `compactWithProgress`)       *)
(*   src/core/agent/worker_runtime.zig       (`WorkerRuntime`,             *)
(*                                            `awaitHistoryPublicationLocked`) *)
(*   src/core/session/session_adapter.zig    (`Session.commitCompaction`,  *)
(*                                            `writeMayHaveLanded`)        *)
(*   src/core/session/session_child_store.zig (`SessionChildCapability.putBlob`, *)
(*                                            `putRecord`)                 *)
(*   src/core/session_manager/api.zig        (`Session.putBlob`)           *)
(*   src/core/cli/cli_ask.zig                (`fx ask` turn commit/exit)   *)
(*   src/core/app/app_session_runtime.zig    (TUI session commit)          *)
(*   src/acp/prompt.zig                      (ACP session commit)          *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxTurns,       \* bound on completed turns
    MaxStage,       \* highest backoff stage (waits stay at this cap forever)
    MaxJobs,        \* process-wide concurrent job cap (4 in production)
    MaxSessions,    \* total sessions sharing MaxJobs (1 detailed + others)
    MaxCompactions, \* bound on successful compactions
    MaxEpochs,      \* bound on external history epoch bumps
    MaxConfigs,     \* bound on monotonic config versions
    Mode

Modes == {
    "design",
    "stale_splice",
    "lost_turns",
    "write_outside_splice",
    "stale_kept_turns",
    "swap_on_save_fail",
    "chat_continues_after_uncertain",
    "uncertain_quiet",
    "retry_ignores_backoff",
    "retry_exceeds_cap",
    "auth_resets_on_turn",
    "perm_resets_on_config",
    "quit_no_cancel_row",
    "quit_drops_owner",
    "between_turn_writes_disk",
    "between_turn_drops_record",
    "usage_uses_current",
    "cap_excludes_left_jobs"
}

ASSUME Mode \in Modes
ASSUME MaxTurns >= 2 /\ MaxStage >= 1 /\ MaxJobs >= 1 /\ MaxSessions >= 1
ASSUME MaxCompactions >= 1 /\ MaxEpochs >= 1 /\ MaxConfigs >= 2

SoftThreshold == 2
CutTurns == 1

TurnStates == {"idle", "open", "stopped"}
JobStates == {"none", "running", "ready", "failed_retry", "failed_auth", "failed_perm"}
BetweenTurnOutcomes == {"ready", "failed_retry", "failed_auth", "failed_perm"}

VARIABLES
    \* Session and turn lifecycle
    turnState,          \* "idle", "open", or "stopped"
    stepZeroSaved,      \* TRUE once the open turn's step-0 prompt has saved
    closed,             \* TRUE after CloseOrQuit
    sessionLatched,     \* TRUE after SessionPersistenceUncertain
    showedUncertainError, \* TRUE once the main error was shown for latching

    \* Completed-turn history and compaction state
    completedTurns,     \* total completed turns (0..MaxTurns)
    prefixEnd,          \* highest turn ID covered by active summary prefix
    historyEnd,         \* highest turn ID present in active history
    committedPrefixEnd, \* highest turn ID durably committed in the store
    committedRecords,   \* count of durably committed compaction records
    compactionCount,    \* count of successful compactions applied
    keptTurns,          \* kept_turns recorded on latest committed summary
    expectedKeptTurns,  \* oracle: actual kept turns at latest commit
    epoch,              \* external history epoch (rewind/fork/reset)
    configVer,          \* monotonic provider/model/team/credential version

    \* Detailed session's single background job slot and snapshot
    jobState,           \* JobStates
    ownSlotCount,       \* 1 while this session has a running job, else 0
    jobSnapPrefix,      \* prefixEnd at snapshot time (0 when jobState="none")
    jobSnapCompleted,   \* completedTurns at snapshot time
    jobSnapCompaction,  \* compactionCount at snapshot time
    jobSnapEpoch,       \* epoch at snapshot time
    jobSnapConfig,      \* configVer at snapshot time

    \* Retry backoff and permanent failure blocks
    backoffStage,       \* 0..MaxStage (exceeds only in retry_exceeds_cap)
    backoffReady,       \* FALSE while waiting on backoff timer
    retryCount,         \* ghost counter of retries launched, saturated at MaxStage + 2
    blockedAuth,        \* TRUE after 401/403/quota until config or compaction
    blockedAuthConfig,  \* configVer when blockedAuth was set (0 when clear)
    authBlockedActive,  \* oracle matching blockedAuth without mutant bugs
    blockedPerm,        \* TRUE after 400/413/non-latching save fail until compaction
    permBlockedActive,  \* oracle matching blockedPerm without mutant bugs

    \* Between-turn buffer, Ctrl+O / trace / usage logs, and quit state
    pendingBetweenTurn, \* TRUE when job finished while turnState = "idle"
    fromBetweenTurn,    \* TRUE when current ready job came from DrainBetweenTurn
    liveCancelLogged,   \* "cancelled" row recorded in live Ctrl+O on quit
    persistedCancelLogged, \* "cancelled" row recorded in persisted Ctrl+O on quit
    liveBetweenTurnOnQuit, \* pending between-turn outcome flushed to live Ctrl+O only
    failLogged,         \* latest failure recorded in live + persisted Ctrl+O + /trace
    quitHadRunning,     \* CloseOrQuit fired while jobState = "running"
    quitFromOpen,       \* CloseOrQuit fired while turnState = "open"
    quitDuringBackoff,  \* CloseOrQuit fired while ~backoffReady
    lastUsage,          \* "none" or [config |-> c, snap |-> s, receipt |-> r]

    \* Process-wide job pool and ownership
    leftRunning,        \* cancelled/abandoned jobs still executing
    leftDone,           \* cancelled/abandoned jobs finished, awaiting ReapLeft
    leftOwned,          \* abandoned jobs still held by an explicit owner
    otherActiveJobs,    \* active jobs belonging to other sessions

    \* Ghost violation and witness flags (never read in transition guards)
    splicedStale,
    wroteOutsideSplice,
    swappedOnSaveFail,
    continuedWhileLatched,
    launchedBeforeBackoff,
    retriedAuthWithoutReset,
    retriedPermWithoutCompaction,
    diskWriteWhileIdle,
    droppedBetweenTurnRecord,
    retrySucceeded,
    authClearedBySync,
    authLiftedBySync,
    betweenTurnSpliced

sessionVars == <<turnState, stepZeroSaved, closed, sessionLatched, showedUncertainError>>
historyVars == <<completedTurns, prefixEnd, historyEnd, committedPrefixEnd, committedRecords,
                 compactionCount, keptTurns, expectedKeptTurns, epoch, configVer>>
jobVars == <<jobState, ownSlotCount, jobSnapPrefix, jobSnapCompleted, jobSnapCompaction,
             jobSnapEpoch, jobSnapConfig>>
retryVars == <<backoffStage, backoffReady, retryCount, blockedAuth, blockedAuthConfig,
               authBlockedActive, blockedPerm, permBlockedActive>>
ioVars == <<pendingBetweenTurn, fromBetweenTurn, liveCancelLogged, persistedCancelLogged,
            liveBetweenTurnOnQuit, failLogged, quitHadRunning, quitFromOpen,
            quitDuringBackoff, lastUsage>>
poolVars == <<leftRunning, leftDone, leftOwned, otherActiveJobs>>
ghostVars == <<splicedStale, wroteOutsideSplice, swappedOnSaveFail, continuedWhileLatched,
               launchedBeforeBackoff, retriedAuthWithoutReset, retriedPermWithoutCompaction,
               diskWriteWhileIdle, droppedBetweenTurnRecord, retrySucceeded,
               authClearedBySync, authLiftedBySync, betweenTurnSpliced>>

vars == <<turnState, stepZeroSaved, closed, sessionLatched, showedUncertainError,
          completedTurns, prefixEnd, historyEnd, committedPrefixEnd, committedRecords,
          compactionCount, keptTurns, expectedKeptTurns, epoch, configVer,
          jobState, ownSlotCount, jobSnapPrefix, jobSnapCompleted, jobSnapCompaction,
          jobSnapEpoch, jobSnapConfig,
          backoffStage, backoffReady, retryCount, blockedAuth, blockedAuthConfig,
          authBlockedActive, blockedPerm, permBlockedActive,
          pendingBetweenTurn, fromBetweenTurn, liveCancelLogged, persistedCancelLogged,
          liveBetweenTurnOnQuit, failLogged, quitHadRunning, quitFromOpen,
          quitDuringBackoff, lastUsage,
          leftRunning, leftDone, leftOwned, otherActiveJobs,
          splicedStale, wroteOutsideSplice, swappedOnSaveFail, continuedWhileLatched,
          launchedBeforeBackoff, retriedAuthWithoutReset, retriedPermWithoutCompaction,
          diskWriteWhileIdle, droppedBetweenTurnRecord, retrySucceeded,
          authClearedBySync, authLiftedBySync, betweenTurnSpliced>>

UsageRecords == [present : BOOLEAN, config : 0..MaxConfigs, snap : 0..MaxConfigs, receipt : BOOLEAN]
NoUsage == [present |-> FALSE, config |-> 0, snap |-> 0, receipt |-> FALSE]

\* TypeOK keeps invariant-tested counters in Nat so planted defects satisfy
\* TypeOK and are caught specifically by their target invariants.
TypeOK ==
    /\ turnState \in TurnStates
    /\ stepZeroSaved \in BOOLEAN
    /\ closed \in BOOLEAN
    /\ sessionLatched \in BOOLEAN
    /\ showedUncertainError \in BOOLEAN
    /\ completedTurns \in 0..MaxTurns
    /\ prefixEnd \in 0..MaxTurns
    /\ historyEnd \in 0..MaxTurns
    /\ committedPrefixEnd \in 0..MaxTurns
    /\ committedRecords \in Nat
    /\ compactionCount \in 0..MaxCompactions
    /\ keptTurns \in 0..MaxTurns
    /\ expectedKeptTurns \in 0..MaxTurns
    /\ epoch \in 0..MaxEpochs
    /\ configVer \in 1..MaxConfigs
    /\ jobState \in JobStates
    /\ ownSlotCount \in Nat
    /\ jobSnapPrefix \in 0..MaxTurns
    /\ jobSnapCompleted \in 0..MaxTurns
    /\ jobSnapCompaction \in 0..MaxCompactions
    /\ jobSnapEpoch \in 0..MaxEpochs
    /\ jobSnapConfig \in 0..MaxConfigs
    /\ backoffStage \in Nat
    /\ backoffReady \in BOOLEAN
    /\ retryCount \in 0..(MaxStage + 2)
    /\ blockedAuth \in BOOLEAN
    /\ blockedAuthConfig \in 0..MaxConfigs
    /\ authBlockedActive \in BOOLEAN
    /\ blockedPerm \in BOOLEAN
    /\ permBlockedActive \in BOOLEAN
    /\ pendingBetweenTurn \in BOOLEAN
    /\ fromBetweenTurn \in BOOLEAN
    /\ liveCancelLogged \in BOOLEAN
    /\ persistedCancelLogged \in BOOLEAN
    /\ liveBetweenTurnOnQuit \in BOOLEAN
    /\ failLogged \in BOOLEAN
    /\ quitHadRunning \in BOOLEAN
    /\ quitFromOpen \in BOOLEAN
    /\ quitDuringBackoff \in BOOLEAN
    /\ lastUsage \in UsageRecords
    /\ leftRunning \in Nat
    /\ leftDone \in Nat
    /\ leftOwned \in Nat
    /\ otherActiveJobs \in 0..(MaxSessions - 1)
    /\ splicedStale \in BOOLEAN
    /\ wroteOutsideSplice \in BOOLEAN
    /\ swappedOnSaveFail \in BOOLEAN
    /\ continuedWhileLatched \in BOOLEAN
    /\ launchedBeforeBackoff \in BOOLEAN
    /\ retriedAuthWithoutReset \in BOOLEAN
    /\ retriedPermWithoutCompaction \in BOOLEAN
    /\ diskWriteWhileIdle \in BOOLEAN
    /\ droppedBetweenTurnRecord \in BOOLEAN
    /\ retrySucceeded \in BOOLEAN
    /\ authClearedBySync \in BOOLEAN
    /\ authLiftedBySync \in BOOLEAN
    /\ betweenTurnSpliced \in BOOLEAN

Init ==
    /\ turnState = "idle"
    /\ stepZeroSaved = FALSE
    /\ closed = FALSE
    /\ sessionLatched = FALSE
    /\ showedUncertainError = FALSE
    /\ completedTurns = 0
    /\ prefixEnd = 0
    /\ historyEnd = 0
    /\ committedPrefixEnd = 0
    /\ committedRecords = 0
    /\ compactionCount = 0
    /\ keptTurns = 0
    /\ expectedKeptTurns = 0
    /\ epoch = 0
    /\ configVer = 1
    /\ jobState = "none"
    /\ ownSlotCount = 0
    /\ jobSnapPrefix = 0
    /\ jobSnapCompleted = 0
    /\ jobSnapCompaction = 0
    /\ jobSnapEpoch = 0
    /\ jobSnapConfig = 0
    /\ backoffStage = 0
    /\ backoffReady = TRUE
    /\ retryCount = 0
    /\ blockedAuth = FALSE
    /\ blockedAuthConfig = 0
    /\ authBlockedActive = FALSE
    /\ blockedPerm = FALSE
    /\ permBlockedActive = FALSE
    /\ pendingBetweenTurn = FALSE
    /\ fromBetweenTurn = FALSE
    /\ liveCancelLogged = FALSE
    /\ persistedCancelLogged = FALSE
    /\ liveBetweenTurnOnQuit = FALSE
    /\ failLogged = FALSE
    /\ quitHadRunning = FALSE
    /\ quitFromOpen = FALSE
    /\ quitDuringBackoff = FALSE
    /\ lastUsage = NoUsage
    /\ leftRunning = 0
    /\ leftDone = 0
    /\ leftOwned = 0
    /\ otherActiveJobs = 0
    /\ splicedStale = FALSE
    /\ wroteOutsideSplice = FALSE
    /\ swappedOnSaveFail = FALSE
    /\ continuedWhileLatched = FALSE
    /\ launchedBeforeBackoff = FALSE
    /\ retriedAuthWithoutReset = FALSE
    /\ retriedPermWithoutCompaction = FALSE
    /\ diskWriteWhileIdle = FALSE
    /\ droppedBetweenTurnRecord = FALSE
    /\ retrySucceeded = FALSE
    /\ authClearedBySync = FALSE
    /\ authLiftedBySync = FALSE
    /\ betweenTurnSpliced = FALSE

rawTurns == completedTurns - prefixEnd
leftJobs == leftRunning + leftDone
activeJobs == ownSlotCount + leftJobs + otherActiveJobs

IsStale ==
    \/ jobSnapEpoch # epoch
    \/ jobSnapCompaction # compactionCount
    \/ jobSnapPrefix # prefixEnd

NextBackoffStage ==
    IF Mode = "retry_exceeds_cap"
    THEN IF backoffStage < MaxStage + 1 THEN backoffStage + 1 ELSE MaxStage + 1
    ELSE IF backoffStage < MaxStage THEN backoffStage + 1 ELSE MaxStage

ClearJobSnap ==
    /\ jobSnapPrefix' = 0
    /\ jobSnapCompleted' = 0
    /\ jobSnapCompaction' = 0
    /\ jobSnapEpoch' = 0
    /\ jobSnapConfig' = 0

ResetRetryAndBlocks ==
    /\ backoffStage' = 0
    /\ backoffReady' = TRUE
    /\ retryCount' = 0
    /\ blockedAuth' = FALSE
    /\ blockedAuthConfig' = 0
    /\ authBlockedActive' = FALSE
    /\ blockedPerm' = FALSE
    /\ permBlockedActive' = FALSE

RecordUsage(hasReceipt) ==
    lastUsage' = IF hasReceipt
                 THEN [present |-> TRUE,
                       config |-> IF Mode = "usage_uses_current" THEN configVer ELSE jobSnapConfig,
                       snap |-> jobSnapConfig,
                       receipt |-> TRUE]
                 ELSE lastUsage

\* A normal user message starts a new turn. A latched session cannot start
\* a new turn (unless the planted bug allows chat to continue), and a normal
\* turn never clears blockedAuth (unless the planted bug resets it).
StartTurn ==
    /\ ~closed
    /\ \/ (turnState = "idle" /\ ~sessionLatched)
       \/ (Mode = "chat_continues_after_uncertain" /\ sessionLatched /\ turnState = "stopped")
    /\ turnState' = "open"
    /\ stepZeroSaved' = FALSE
    /\ continuedWhileLatched' = (continuedWhileLatched \/ sessionLatched)
    /\ IF Mode = "auth_resets_on_turn" /\ blockedAuth
       THEN /\ blockedAuth' = FALSE
            /\ blockedAuthConfig' = 0
            /\ UNCHANGED <<backoffStage, backoffReady, retryCount, authBlockedActive,
                           blockedPerm, permBlockedActive>>
       ELSE UNCHANGED retryVars
    /\ UNCHANGED <<closed, sessionLatched, showedUncertainError, historyVars, jobVars,
                   ioVars, poolVars,
                   splicedStale, wroteOutsideSplice, swappedOnSaveFail,
                   launchedBeforeBackoff, retriedAuthWithoutReset,
                   retriedPermWithoutCompaction, diskWriteWhileIdle,
                   droppedBetweenTurnRecord, retrySucceeded,
                   authClearedBySync, authLiftedBySync, betweenTurnSpliced>>

\* Drain a job that finished while idle into persisted and live Ctrl+O
\* strictly before step-0 saves.
DrainBetweenTurn ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ pendingBetweenTurn
    /\ ~stepZeroSaved
    /\ pendingBetweenTurn' = FALSE
    /\ droppedBetweenTurnRecord' = (droppedBetweenTurnRecord \/ Mode = "between_turn_drops_record")
    /\ \E hasReceipt \in BOOLEAN :
        /\ RecordUsage(hasReceipt)
        /\ CASE jobState = "ready" ->
                 /\ fromBetweenTurn' = TRUE
                 /\ UNCHANGED <<jobVars, retryVars, failLogged>>
            [] jobState = "failed_retry" ->
                 /\ jobState' = "none"
                 /\ ownSlotCount' = 0
                 /\ ClearJobSnap
                 /\ backoffStage' = NextBackoffStage
                 /\ backoffReady' = FALSE
                 /\ failLogged' = TRUE
                 /\ fromBetweenTurn' = FALSE
                 /\ UNCHANGED <<retryCount, blockedAuth, blockedAuthConfig,
                                authBlockedActive, blockedPerm, permBlockedActive>>
            [] jobState = "failed_auth" ->
                 /\ jobState' = "none"
                 /\ ownSlotCount' = 0
                 /\ ClearJobSnap
                 /\ backoffStage' = 0
                 /\ backoffReady' = TRUE
                 /\ retryCount' = 0
                 /\ blockedAuth' = TRUE
                 /\ blockedAuthConfig' = configVer
                 /\ authBlockedActive' = TRUE
                 /\ failLogged' = TRUE
                 /\ fromBetweenTurn' = FALSE
                 /\ UNCHANGED <<blockedPerm, permBlockedActive>>
            [] jobState = "failed_perm" ->
                 /\ jobState' = "none"
                 /\ ownSlotCount' = 0
                 /\ ClearJobSnap
                 /\ backoffStage' = 0
                 /\ backoffReady' = TRUE
                 /\ retryCount' = 0
                 /\ blockedPerm' = TRUE
                 /\ permBlockedActive' = TRUE
                 /\ failLogged' = TRUE
                 /\ fromBetweenTurn' = FALSE
                 /\ UNCHANGED <<blockedAuth, blockedAuthConfig, authBlockedActive>>
    /\ UNCHANGED <<sessionVars, historyVars, liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, quitHadRunning, quitFromOpen,
                   quitDuringBackoff, poolVars,
                   splicedStale, wroteOutsideSplice, swappedOnSaveFail,
                   continuedWhileLatched, launchedBeforeBackoff,
                   retriedAuthWithoutReset, retriedPermWithoutCompaction,
                   diskWriteWhileIdle, retrySucceeded, authClearedBySync,
                   authLiftedBySync, betweenTurnSpliced>>

\* Persist the open turn's step-0 prompt only after any pending between-turn
\* completion has been drained.
SaveStepZero ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ ~stepZeroSaved
    /\ ~pendingBetweenTurn
    /\ stepZeroSaved' = TRUE
    /\ UNCHANGED <<turnState, closed, sessionLatched, showedUncertainError,
                   historyVars, jobVars, retryVars, ioVars, poolVars, ghostVars>>

\* Complete the open turn; any running or ready background job stays alive
\* across open -> idle.
EndTurn ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ stepZeroSaved
    /\ ~pendingBetweenTurn
    /\ jobState \in {"none", "running", "ready"}
    /\ completedTurns < MaxTurns
    /\ turnState' = "idle"
    /\ stepZeroSaved' = FALSE
    /\ completedTurns' = completedTurns + 1
    /\ historyEnd' = historyEnd + 1
    /\ UNCHANGED <<closed, sessionLatched, showedUncertainError,
                   prefixEnd, committedPrefixEnd, committedRecords,
                   compactionCount, keptTurns, expectedKeptTurns, epoch, configVer,
                   jobVars, retryVars, ioVars, poolVars, ghostVars>>

\* Optional launch once soft threshold is reached (modeled as an optional
\* transition when rawTurns >= SoftThreshold). No MaxAttempts cap exists:
\* retries may repeat indefinitely once backoffStage saturates at MaxStage.
LaunchJob ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ ~pendingBetweenTurn
    /\ rawTurns >= SoftThreshold
    /\ compactionCount < MaxCompactions
    /\ jobState = "none"
    /\ ownSlotCount = 0
    /\ ~blockedAuth
    /\ ~blockedPerm
    /\ (backoffReady \/ Mode = "retry_ignores_backoff")
    /\ IF Mode = "cap_excludes_left_jobs"
       THEN ownSlotCount + otherActiveJobs < MaxJobs
       ELSE activeJobs < MaxJobs
    /\ jobState' = "running"
    /\ ownSlotCount' = 1
    /\ jobSnapPrefix' = prefixEnd
    /\ jobSnapCompleted' = completedTurns
    /\ jobSnapCompaction' = compactionCount
    /\ jobSnapEpoch' = epoch
    /\ jobSnapConfig' = configVer
    \* Ghost retry counter saturates at MaxStage + 2 without capping launches.
    /\ retryCount' = IF backoffStage > 0
                     THEN IF retryCount < MaxStage + 2 THEN retryCount + 1 ELSE retryCount
                     ELSE retryCount
    /\ launchedBeforeBackoff' = (launchedBeforeBackoff \/ ~backoffReady)
    /\ retriedAuthWithoutReset' = (retriedAuthWithoutReset \/ authBlockedActive)
    /\ retriedPermWithoutCompaction' = (retriedPermWithoutCompaction \/ permBlockedActive)
    /\ authLiftedBySync' = (authLiftedBySync \/ authClearedBySync)
    /\ authClearedBySync' = FALSE
    /\ fromBetweenTurn' = FALSE
    /\ UNCHANGED <<sessionVars, historyVars, backoffStage, backoffReady,
                   blockedAuth, blockedAuthConfig, authBlockedActive,
                   blockedPerm, permBlockedActive,
                   pendingBetweenTurn, liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, failLogged, quitHadRunning, quitFromOpen,
                   quitDuringBackoff, lastUsage, poolVars,
                   splicedStale, wroteOutsideSplice, swappedOnSaveFail,
                   continuedWhileLatched, diskWriteWhileIdle,
                   droppedBetweenTurnRecord, retrySucceeded, betweenTurnSpliced>>

\* Background job finishes ready while a turn is open. Must not write
\* compaction records or mutate history outside splice.
JobFinishReady ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ jobState = "running"
    /\ jobState' = "ready"
    /\ ownSlotCount' = 0
    /\ \E hasReceipt \in BOOLEAN : RecordUsage(hasReceipt)
    /\ IF Mode = "write_outside_splice"
       THEN /\ committedRecords' = committedRecords + 1
            /\ wroteOutsideSplice' = TRUE
       ELSE /\ UNCHANGED <<committedRecords, wroteOutsideSplice>>
    /\ UNCHANGED <<sessionVars, completedTurns, prefixEnd, historyEnd,
                   committedPrefixEnd, compactionCount, keptTurns,
                   expectedKeptTurns, epoch, configVer,
                   jobSnapPrefix, jobSnapCompleted, jobSnapCompaction,
                   jobSnapEpoch, jobSnapConfig, retryVars,
                   pendingBetweenTurn, fromBetweenTurn, liveCancelLogged,
                   persistedCancelLogged, liveBetweenTurnOnQuit, failLogged,
                   quitHadRunning, quitFromOpen, quitDuringBackoff, poolVars,
                   splicedStale, swappedOnSaveFail, continuedWhileLatched,
                   launchedBeforeBackoff, retriedAuthWithoutReset,
                   retriedPermWithoutCompaction, diskWriteWhileIdle,
                   droppedBetweenTurnRecord, retrySucceeded,
                   authClearedBySync, authLiftedBySync, betweenTurnSpliced>>

\* Transient failure (429/5xx/transport) while a turn is open.
JobFailRetry ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ jobState = "running"
    /\ jobState' = "none"
    /\ ownSlotCount' = 0
    /\ ClearJobSnap
    /\ backoffStage' = NextBackoffStage
    /\ backoffReady' = FALSE
    /\ failLogged' = TRUE
    /\ \E hasReceipt \in BOOLEAN : RecordUsage(hasReceipt)
    /\ UNCHANGED <<sessionVars, historyVars, retryCount, blockedAuth,
                   blockedAuthConfig, authBlockedActive, blockedPerm,
                   permBlockedActive, pendingBetweenTurn, fromBetweenTurn,
                   liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, quitHadRunning, quitFromOpen,
                   quitDuringBackoff, poolVars, ghostVars>>

\* Auth or quota permanent failure (401/403/quota) while a turn is open.
JobFailAuth ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ jobState = "running"
    /\ jobState' = "none"
    /\ ownSlotCount' = 0
    /\ ClearJobSnap
    /\ backoffStage' = 0
    /\ backoffReady' = TRUE
    /\ retryCount' = 0
    /\ blockedAuth' = TRUE
    /\ blockedAuthConfig' = configVer
    /\ authBlockedActive' = TRUE
    /\ failLogged' = TRUE
    /\ \E hasReceipt \in BOOLEAN : RecordUsage(hasReceipt)
    /\ UNCHANGED <<sessionVars, historyVars, blockedPerm, permBlockedActive,
                   pendingBetweenTurn, fromBetweenTurn, liveCancelLogged,
                   persistedCancelLogged, liveBetweenTurnOnQuit, quitHadRunning,
                   quitFromOpen, quitDuringBackoff, poolVars, ghostVars>>

\* Other permanent failure (400/413) while a turn is open.
JobFailPerm ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ jobState = "running"
    /\ jobState' = "none"
    /\ ownSlotCount' = 0
    /\ ClearJobSnap
    /\ backoffStage' = 0
    /\ backoffReady' = TRUE
    /\ retryCount' = 0
    /\ blockedPerm' = TRUE
    /\ permBlockedActive' = TRUE
    /\ failLogged' = TRUE
    /\ \E hasReceipt \in BOOLEAN : RecordUsage(hasReceipt)
    /\ UNCHANGED <<sessionVars, historyVars, blockedAuth, blockedAuthConfig,
                   authBlockedActive, pendingBetweenTurn, fromBetweenTurn,
                   liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, quitHadRunning, quitFromOpen,
                   quitDuringBackoff, poolVars, ghostVars>>

\* Background job finishes while turnState = "idle". Must buffer the outcome
\* without modifying history, committedRecords, persisted Ctrl+O, or live Ctrl+O.
JobFinishBetweenTurns ==
    /\ turnState = "idle"
    /\ ~closed
    /\ ~sessionLatched
    /\ jobState = "running"
    /\ \E outcome \in BetweenTurnOutcomes : jobState' = outcome
    /\ ownSlotCount' = 0
    /\ pendingBetweenTurn' = TRUE
    /\ diskWriteWhileIdle' = (diskWriteWhileIdle \/ Mode = "between_turn_writes_disk")
    /\ UNCHANGED <<sessionVars, historyVars,
                   jobSnapPrefix, jobSnapCompleted, jobSnapCompaction,
                   jobSnapEpoch, jobSnapConfig, retryVars,
                   fromBetweenTurn, liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, failLogged, quitHadRunning,
                   quitFromOpen, quitDuringBackoff, lastUsage, poolVars,
                   splicedStale, wroteOutsideSplice, swappedOnSaveFail,
                   continuedWhileLatched, launchedBeforeBackoff,
                   retriedAuthWithoutReset, retriedPermWithoutCompaction,
                   droppedBetweenTurnRecord, retrySucceeded,
                   authClearedBySync, authLiftedBySync, betweenTurnSpliced>>

\* Discard a stale ready job without touching history or committed records.
SpliceDiscardStale ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ ~pendingBetweenTurn
    /\ jobState = "ready"
    /\ IsStale
    /\ jobState' = "none"
    /\ ownSlotCount' = 0
    /\ ClearJobSnap
    /\ fromBetweenTurn' = FALSE
    /\ UNCHANGED <<sessionVars, historyVars, retryVars, pendingBetweenTurn,
                   liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, failLogged, quitHadRunning,
                   quitFromOpen, quitDuringBackoff, lastUsage, poolVars, ghostVars>>

\* Save and splice a ready snapshot into active history, preserving every
\* kept turn and every post-snapshot completed turn.
SpliceSuccess ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ ~pendingBetweenTurn
    /\ jobState = "ready"
    /\ (~IsStale \/ Mode = "stale_splice")
    /\ compactionCount < MaxCompactions
    /\ LET newPrefix == jobSnapPrefix + CutTurns
           actualKept == IF completedTurns >= newPrefix THEN completedTurns - newPrefix ELSE 0
           snapKept == IF jobSnapCompleted >= newPrefix THEN jobSnapCompleted - newPrefix ELSE 0
       IN /\ newPrefix <= MaxTurns
          /\ committedPrefixEnd' = newPrefix
          /\ committedRecords' = committedRecords + 1
          /\ prefixEnd' = newPrefix
          /\ historyEnd' = IF Mode = "lost_turns" THEN jobSnapCompleted ELSE completedTurns
          /\ compactionCount' = compactionCount + 1
          /\ expectedKeptTurns' = actualKept
          /\ keptTurns' = IF Mode = "stale_kept_turns" THEN snapKept ELSE actualKept
    /\ jobState' = "none"
    /\ ownSlotCount' = 0
    /\ ClearJobSnap
    /\ ResetRetryAndBlocks
    /\ fromBetweenTurn' = FALSE
    /\ splicedStale' = (splicedStale \/ IsStale)
    /\ retrySucceeded' = (retrySucceeded \/ retryCount > 0)
    /\ betweenTurnSpliced' = (betweenTurnSpliced \/ fromBetweenTurn)
    /\ UNCHANGED <<sessionVars, completedTurns, epoch, configVer,
                   pendingBetweenTurn, liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, failLogged, quitHadRunning,
                   quitFromOpen, quitDuringBackoff, lastUsage, poolVars,
                   wroteOutsideSplice, swappedOnSaveFail, continuedWhileLatched,
                   launchedBeforeBackoff, retriedAuthWithoutReset,
                   retriedPermWithoutCompaction, diskWriteWhileIdle,
                   droppedBetweenTurnRecord, authClearedBySync, authLiftedBySync>>

\* Non-latching save failure (e.g. TooLarge / NoSpaceLeft on putBlob with a
\* healthy session): history stays unchanged, blockedPerm is set, session
\* remains writable, and failure is logged to live + persisted Ctrl+O + /trace.
SpliceSaveFailNonLatching ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ ~pendingBetweenTurn
    /\ jobState = "ready"
    /\ ~IsStale
    /\ IF Mode = "swap_on_save_fail"
       THEN /\ prefixEnd' = jobSnapPrefix + CutTurns
            /\ swappedOnSaveFail' = TRUE
       ELSE /\ UNCHANGED <<prefixEnd, swappedOnSaveFail>>
    /\ jobState' = "none"
    /\ ownSlotCount' = 0
    /\ ClearJobSnap
    /\ backoffStage' = 0
    /\ backoffReady' = TRUE
    /\ retryCount' = 0
    /\ blockedPerm' = TRUE
    /\ permBlockedActive' = TRUE
    /\ failLogged' = TRUE
    /\ fromBetweenTurn' = FALSE
    /\ UNCHANGED <<sessionVars, completedTurns, historyEnd, committedPrefixEnd,
                   committedRecords, compactionCount, keptTurns,
                   expectedKeptTurns, epoch, configVer,
                   blockedAuth, blockedAuthConfig, authBlockedActive,
                   pendingBetweenTurn, liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, quitHadRunning, quitFromOpen,
                   quitDuringBackoff, lastUsage, poolVars,
                   splicedStale, wroteOutsideSplice, continuedWhileLatched,
                   launchedBeforeBackoff, retriedAuthWithoutReset,
                   retriedPermWithoutCompaction, diskWriteWhileIdle,
                   droppedBetweenTurnRecord, retrySucceeded,
                   authClearedBySync, authLiftedBySync, betweenTurnSpliced>>

\* SessionPersistenceUncertain save failure: latches the session, shows the
\* main error, stops chat, leaves history unchanged, and records the failure
\* in live + persisted Ctrl+O + /trace (RULES H1).
SpliceSaveFailUncertain ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ ~pendingBetweenTurn
    /\ jobState = "ready"
    /\ ~IsStale
    /\ IF Mode = "swap_on_save_fail"
       THEN /\ prefixEnd' = jobSnapPrefix + CutTurns
            /\ swappedOnSaveFail' = TRUE
       ELSE /\ UNCHANGED <<prefixEnd, swappedOnSaveFail>>
    /\ sessionLatched' = TRUE
    /\ showedUncertainError' = (Mode # "uncertain_quiet")
    /\ turnState' = "stopped"
    /\ jobState' = "none"
    /\ ownSlotCount' = 0
    /\ ClearJobSnap
    /\ failLogged' = TRUE
    /\ fromBetweenTurn' = FALSE
    /\ UNCHANGED <<stepZeroSaved, closed, completedTurns, historyEnd,
                   committedPrefixEnd, committedRecords, compactionCount,
                   keptTurns, expectedKeptTurns, epoch, configVer, retryVars,
                   pendingBetweenTurn, liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, quitHadRunning, quitFromOpen,
                   quitDuringBackoff, lastUsage, poolVars,
                   splicedStale, wroteOutsideSplice, continuedWhileLatched,
                   launchedBeforeBackoff, retriedAuthWithoutReset,
                   retriedPermWithoutCompaction, diskWriteWhileIdle,
                   droppedBetweenTurnRecord, retrySucceeded,
                   authClearedBySync, authLiftedBySync, betweenTurnSpliced>>

\* Backoff timer expires, allowing the next retry launch.
BackoffTick ==
    /\ ~backoffReady
    /\ ~closed
    /\ ~sessionLatched
    /\ jobState = "none"
    /\ ~blockedAuth
    /\ ~blockedPerm
    /\ backoffReady' = TRUE
    /\ UNCHANGED <<sessionVars, historyVars, jobVars, backoffStage, retryCount,
                   blockedAuth, blockedAuthConfig, authBlockedActive,
                   blockedPerm, permBlockedActive, ioVars, poolVars, ghostVars>>

\* Provider, model, team, or credential changes. Clears blockedAuth (when
\* version advances) but never clears blockedPerm in the design.
ChangeConfig ==
    /\ ~closed
    /\ ~sessionLatched
    /\ configVer < MaxConfigs
    /\ LET nextCfg == configVer + 1 IN
       /\ configVer' = nextCfg
       /\ IF blockedAuth /\ nextCfg # blockedAuthConfig
          THEN /\ blockedAuth' = FALSE
               /\ blockedAuthConfig' = 0
               /\ authBlockedActive' = FALSE
          ELSE UNCHANGED <<blockedAuth, blockedAuthConfig, authBlockedActive>>
       /\ IF Mode = "perm_resets_on_config" /\ blockedPerm
          THEN /\ blockedPerm' = FALSE
               /\ UNCHANGED permBlockedActive
          ELSE UNCHANGED <<blockedPerm, permBlockedActive>>
    /\ authClearedBySync' = FALSE
    /\ UNCHANGED <<sessionVars, completedTurns, prefixEnd, historyEnd,
                   committedPrefixEnd, committedRecords, compactionCount,
                   keptTurns, expectedKeptTurns, epoch, jobVars,
                   backoffStage, backoffReady, retryCount, ioVars, poolVars,
                   splicedStale, wroteOutsideSplice, swappedOnSaveFail,
                   continuedWhileLatched, launchedBeforeBackoff,
                   retriedAuthWithoutReset, retriedPermWithoutCompaction,
                   diskWriteWhileIdle, droppedBetweenTurnRecord,
                   retrySucceeded, authLiftedBySync, betweenTurnSpliced>>

\* External history rewrite (rewind, fork, reset) advances epoch.
EpochBump ==
    /\ ~closed
    /\ ~sessionLatched
    /\ epoch < MaxEpochs
    /\ epoch' = epoch + 1
    /\ UNCHANGED <<sessionVars, completedTurns, prefixEnd, historyEnd,
                   committedPrefixEnd, committedRecords, compactionCount,
                   keptTurns, expectedKeptTurns, configVer, jobVars,
                   retryVars, ioVars, poolVars, ghostVars>>

\* Hard-limit synchronous compaction: cancels any running background job
\* without waiting (moving it to leftJobs with an explicit owner), discards
\* any ready job, commits synchronously, and resets backoff and blocks.
HardLimitSync ==
    /\ turnState = "open"
    /\ ~closed
    /\ ~sessionLatched
    /\ ~pendingBetweenTurn
    /\ rawTurns >= SoftThreshold
    /\ compactionCount < MaxCompactions
    /\ LET newPrefix == prefixEnd + CutTurns
           actualKept == completedTurns - newPrefix
           wasRunning == (jobState = "running")
       IN /\ newPrefix <= MaxTurns
          /\ committedPrefixEnd' = newPrefix
          /\ committedRecords' = committedRecords + 1
          /\ prefixEnd' = newPrefix
          /\ compactionCount' = compactionCount + 1
          /\ keptTurns' = actualKept
          /\ expectedKeptTurns' = actualKept
          /\ IF wasRunning
             THEN /\ leftRunning' = leftRunning + 1
                  /\ leftOwned' = leftOwned + 1
                  /\ jobState' = "none"
                  /\ ownSlotCount' = 0
                  /\ ClearJobSnap
             ELSE IF jobState = "ready"
                  THEN /\ jobState' = "none"
                       /\ ownSlotCount' = 0
                       /\ ClearJobSnap
                       /\ UNCHANGED <<leftRunning, leftOwned>>
                  ELSE UNCHANGED <<jobVars, leftRunning, leftOwned>>
          /\ authClearedBySync' = (authClearedBySync \/ blockedAuth)
    /\ ResetRetryAndBlocks
    /\ fromBetweenTurn' = FALSE
    /\ UNCHANGED <<sessionVars, completedTurns, historyEnd, epoch, configVer,
                   pendingBetweenTurn, liveCancelLogged, persistedCancelLogged,
                   liveBetweenTurnOnQuit, failLogged, quitHadRunning,
                   quitFromOpen, quitDuringBackoff, lastUsage,
                   leftDone, otherActiveJobs,
                   splicedStale, wroteOutsideSplice, swappedOnSaveFail,
                   continuedWhileLatched, launchedBeforeBackoff,
                   retriedAuthWithoutReset, retriedPermWithoutCompaction,
                   diskWriteWhileIdle, droppedBetweenTurnRecord,
                   retrySucceeded, authLiftedBySync, betweenTurnSpliced>>

\* Close or quit in a single atomic step with zero wait, even if a job is
\* running or a retry wait is pending. Running jobs get a "cancelled" row in
\* live Ctrl+O (and persisted Ctrl+O iff turnState = "open") before transfer
\* to leftJobs under a single owner. Pending between-turn outcomes while idle
\* flush to live Ctrl+O only.
CloseOrQuit ==
    /\ ~closed
    /\ (turnState \in {"open", "idle"} \/ (turnState = "stopped" /\ sessionLatched))
    /\ LET wasRunning == (jobState = "running")
           wasOpen == (turnState = "open")
           wasIdle == (turnState = "idle")
       IN /\ closed' = TRUE
          /\ turnState' = "stopped"
          /\ quitHadRunning' = wasRunning
          /\ quitFromOpen' = wasOpen
          /\ quitDuringBackoff' = ~backoffReady
          /\ IF wasRunning
             THEN /\ liveCancelLogged' = (Mode # "quit_no_cancel_row")
                  /\ persistedCancelLogged' = (wasOpen /\ Mode # "quit_no_cancel_row")
                  /\ leftRunning' = leftRunning + 1
                  /\ leftOwned' = IF Mode = "quit_drops_owner" THEN leftOwned ELSE leftOwned + 1
             ELSE /\ UNCHANGED <<liveCancelLogged, persistedCancelLogged, leftRunning, leftOwned>>
          /\ liveBetweenTurnOnQuit' = (wasIdle /\ pendingBetweenTurn)
          /\ pendingBetweenTurn' = FALSE
          /\ fromBetweenTurn' = FALSE
          /\ jobState' = "none"
          /\ ownSlotCount' = 0
          /\ ClearJobSnap
    /\ UNCHANGED <<stepZeroSaved, sessionLatched, showedUncertainError,
                   historyVars, retryVars, failLogged, lastUsage,
                   leftDone, otherActiveJobs, ghostVars>>

\* An abandoned job finishes executing; it still counts toward activeJobs
\* until ReapLeft reclaims it.
LeftJobFinish ==
    /\ leftRunning > 0
    /\ leftRunning' = leftRunning - 1
    /\ leftDone' = leftDone + 1
    /\ UNCHANGED <<sessionVars, historyVars, jobVars, retryVars, ioVars,
                   leftOwned, otherActiveJobs, ghostVars>>

\* The single owner reaps a finished abandoned job, releasing its slot.
ReapLeft ==
    /\ leftDone > 0
    /\ leftDone' = leftDone - 1
    /\ leftOwned' = IF leftOwned > 0 THEN leftOwned - 1 ELSE 0
    /\ UNCHANGED <<sessionVars, historyVars, jobVars, retryVars, ioVars,
                   leftRunning, otherActiveJobs, ghostVars>>

\* Another session sharing the process-wide MaxJobs pool starts a job.
OtherSessionStart ==
    /\ (~closed \/ leftJobs > 0)
    /\ otherActiveJobs < MaxSessions - 1
    /\ activeJobs < MaxJobs
    /\ otherActiveJobs' = otherActiveJobs + 1
    /\ UNCHANGED <<sessionVars, historyVars, jobVars, retryVars, ioVars,
                   leftRunning, leftDone, leftOwned, ghostVars>>

\* Another session's job completes and releases its slot.
OtherSessionFinish ==
    /\ otherActiveJobs > 0
    /\ otherActiveJobs' = otherActiveJobs - 1
    /\ UNCHANGED <<sessionVars, historyVars, jobVars, retryVars, ioVars,
                   leftRunning, leftDone, leftOwned, ghostVars>>

Next ==
    \/ StartTurn
    \/ DrainBetweenTurn
    \/ SaveStepZero
    \/ EndTurn
    \/ LaunchJob
    \/ JobFinishReady
    \/ JobFailRetry
    \/ JobFailAuth
    \/ JobFailPerm
    \/ JobFinishBetweenTurns
    \/ SpliceDiscardStale
    \/ SpliceSuccess
    \/ SpliceSaveFailNonLatching
    \/ SpliceSaveFailUncertain
    \/ BackoffTick
    \/ ChangeConfig
    \/ EpochBump
    \/ HardLimitSync
    \/ CloseOrQuit
    \/ LeftJobFinish
    \/ ReapLeft
    \/ OtherSessionStart
    \/ OtherSessionFinish

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Safety invariants
\* ---------------------------------------------------------------------------

SingleJobPerSession == ownSlotCount <= 1

NoStaleSplice == ~splicedStale

NoLostPostSnapshotTurns == historyEnd = completedTurns

KeptTurnsParity == keptTurns = expectedKeptTurns

SaveBeforeSwap == (prefixEnd = committedPrefixEnd) /\ ~swappedOnSaveFail

NoWriteOutsideSplice == ~wroteOutsideSplice /\ (committedRecords = compactionCount)

NoContinueWhenSessionLatched ==
    (sessionLatched => turnState = "stopped") /\ ~continuedWhileLatched

UncertainShowsMainError ==
    sessionLatched => (showedUncertainError /\ failLogged)

RetryStageBounded == backoffStage <= MaxStage

NoRetryBeforeBackoff ==
    ~launchedBeforeBackoff /\ (~backoffReady => jobState # "running")

NoRetryOnAuthWithoutReset == ~retriedAuthWithoutReset

NoRetryOnPermWithoutCompaction == ~retriedPermWithoutCompaction

QuitNeverWaitsAndLogsCancel ==
    /\ closed => (turnState = "stopped" /\ jobState = "none" /\ ownSlotCount = 0)
    /\ (closed /\ quitHadRunning) =>
           /\ liveCancelLogged
           /\ (persistedCancelLogged <=> quitFromOpen)
    /\ leftOwned = leftJobs

BetweenTurnNoDiskWrite ==
    /\ ~diskWriteWhileIdle
    /\ ~(stepZeroSaved /\ pendingBetweenTurn)
    /\ ~droppedBetweenTurnRecord
    /\ (closed /\ ~quitFromOpen) => ~persistedCancelLogged

UsageUsesSnapshotConfig ==
    lastUsage.present => (lastUsage.receipt /\ lastUsage.config = lastUsage.snap /\ lastUsage.config \in 1..MaxConfigs)

ProcessCapRespected == activeJobs <= MaxJobs

\* ---------------------------------------------------------------------------
\* Reachability witnesses (the design MUST violate every one of these)
\* ---------------------------------------------------------------------------

WitnessNoRetrySucceeds == ~retrySucceeded

WitnessNoRetryAtCap == ~(backoffStage = MaxStage /\ retryCount > MaxStage + 1)

WitnessNoAuthLiftedBySync == ~authLiftedBySync

WitnessNoQuitMidJob == ~(closed /\ quitHadRunning)

WitnessNoQuitDuringBackoff == ~(closed /\ quitDuringBackoff)

WitnessNoBetweenTurnSplice == ~betweenTurnSpliced

WitnessNoUncertainStops ==
    ~(sessionLatched /\ showedUncertainError /\ turnState = "stopped")
=============================================================================
