------------------------------- MODULE Recovery -------------------------------
(***************************************************************************)
(* fx's recovery module for one request (src/core/recovery/recovery.zig),  *)
(* and the world around it.                                                *)
(*                                                                         *)
(* The module is a pure state machine: fx reports an event, step() returns *)
(* a Plan, fx carries it out. Each reaction is folded into the world step  *)
(* that triggers it, because step() is instantaneous and does no I/O.      *)
(*                                                                         *)
(* The module has one job: get a complete response for one request. Tools  *)
(* and the turn loop belong to fx and are not modeled here. The world may  *)
(* inject at most MaxFaults disruptions (dropped requests, network loss,   *)
(* a broken gateway, sign-in or quota trouble, crashes, closed windows)    *)
(* and then heals, which is what lets Heals be checked.                    *)
(*                                                                         *)
(* The world's trouble that only the user can fix is a sign-in here, as   *)
(* the driver reports it. While the module waits for a sign-in it resends *)
(* now and then without the user (SignInPoll), and that resend keeps the  *)
(* sign-in status, so fx never opens a second sign-in for it. Quota       *)
(* trouble asks without resending; recovery.zig's own tests pin that.     *)
(*                                                                         *)
(* The provider's content filter may block the request's reply. On every *)
(* host the module resends the blocked request at once, up to             *)
(* FilterResends times in a row, and the next block needs the user         *)
(* (FilterBounded). The interactive app then waits for the user            *)
(* (AskingHostWaits). A host that cannot ask (`unattended`), such as       *)
(* `fx ask`, ACP, their subagents, or libfx (TUI subagents ask): fx ends   *)
(* the turn on its own error (HostEnds, CannotAskEnds). `fx acp` keeps the *)
(* record, so a death there counts when the session opens in the           *)
(* interactive app, and libfx keeps its own journal; but a client's        *)
(* `continueRecovery` starts the request without a record that would ask   *)
(* first (`src/acp/prompt.zig` `resumeRecord`), so the module never asks   *)
(* such a host after a death. The turn loop ends a sign-in or quota        *)
(* failure there before the module hears of it, so this model gives it     *)
(* neither process deaths nor that trouble.                                *)
(*                                                                         *)
(* The turn loop routes each request's network, gateway, and rate-limit    *)
(* failures through the module, and fx saves the module's record with the  *)
(* session, so a closed window or a crash resumes on the next launch       *)
(* (Resume.tla models that side). Each host counts abrupt deaths of the    *)
(* turn at any point in it and passes that count in `start`. At            *)
(* CrashLoopAfter crashes the module ends the request as `crash_loop`      *)
(* before decoding, saving, or sending (CrashLoopStops). Otherwise fx      *)
(* stops on its own only after the third unreadable reply, or the third OS *)
(* error that Zig has no name for, in one request (ending the turn without *)
(* reporting it), or a budgeted host (`fx ask` and its subagents) spends   *)
(* its retry budget (`BudgetEnds`, ending with done_failed). Non-budgeted  *)
(* hosts (TUI, ACP, their subagents, libfx) add no cap. A provider can set *)
(* its own waits for its 5xx failures, as the Google AI Ultra plan does    *)
(* for a 503 or 504 (`capped`): the module waits exactly those, and the    *)
(* failure after the last one ends the request with done_failed on every  *)
(* host (`ScheduleEnds`). NeverGivesUp holds because `done_failed` happens *)
(* only on unattended hosts or for such a capped request.                 *)
(* tests/tla/drivers/recovery/driver.ts walks recovery.zig along this      *)
(* model.                                                                  *)
(*                                                                         *)
(* The request carries effort update messages (GPT-6 and later). When the  *)
(* model's own provider fails, the AI Gateway may send it on to a fallback *)
(* that takes none and refuses the whole request (`refuses`). fx reports   *)
(* that refusal, and the module sends the request again at once without    *)
(* the updates, once: every later send of the request goes without them    *)
(* (DropsUpdatesOnce). A request without updates never meets the refusal,  *)
(* so it is this model with no refusal. A new process builds the request   *)
(* again with its updates, since the module saves no such flag.            *)
(*                                                                         *)
(* fx itself can fail a send before it leaves (`localFault`), as a bad     *)
(* gateway address or a settings guard did. Nothing reached the provider,  *)
(* so a resend cannot repeat work, but fx cannot tell when its own cause   *)
(* is gone. A host that can ask waits for the person (NotSentAsks), and a  *)
(* relaunch, which can clear the cause, sends the request once by itself   *)
(* (NotSentResendsOnRelaunch). A host that cannot ask ends the turn on the *)
(* error before the module hears, as before, so it has no such fault.      *)
(*                                                                         *)
(* Bug selects one planted defect. Each is a bug fx has had or a promise   *)
(* the API makes; check.sh names the rule that must catch it.              *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxFaults,   \* disruptions the world may inject before it heals for good
    Ladder,      \* consecutive counted failures that trigger the stall defect
    Bug          \* "none", or the name of one planted defect

Bugs == {"none", "stall_stop", "no_wake", "stale_socket", "frozen_status",
         "no_closing", "no_guard", "hot_retry", "send_without_save",
         "poll_reopens", "poll_drop_reasks", "yield_retry_status",
         "filter_unbounded", "filter_asks_early", "cannot_ask_resends",
         "asking_host_resends", "filter_answer_keeps_count",
         "budget_on_unbudgeted", "budget_never_ends", "updates_return",
         "schedule_never_ends", "schedule_on_uncapped",
         "not_sent_ends", "not_sent_relaunch_asks", "pick_dropped",
         "fallback_twice", "fallback_mutates_choice", "fallback_replays_tool",
         "fallback_no_end", "fallback_retries_next",
         "fallback_skips_chosen_retry",
         \* Planted in RecoveryTimed.tla.
         "unbounded_wait", "frozen_countdown", "handoff", "poll_hot",
         "never_poll"}

ASSUME /\ MaxFaults \in Nat /\ Ladder \in 1..4 /\ Bug \in Bugs

Min(a, b) == IF a < b THEN a ELSE b

\* done_failed: fx ended the turn on its own error, because the request
\* needs the user on an unattended host, or a budgeted host (fx ask/subagent)
\* ended the turn because its retry budget ran out.
\* done_crash_loop: a start found the turn at CrashLoopAfter abrupt deaths.
Phases   == {"working", "waiting", "need_user", "done_ok", "done_cancel",
             "done_failed", "done_crash_loop", "stopped"}
Active   == {"working", "waiting", "need_user"}
Terminal == Phases \ Active
\* failed: fx's own terminal status, which replaces the module's.
Statuses == {"clear", "waiting", "retrying", "need_user", "stopped", "failed",
             "none"}
Alarms   == {"waiting", "retrying", "need_user", "stopped", "failed"}
MaxAttempt == 3   \* attempts saturate here; status only distinguishes 1 from >1
FilterResends == 3   \* recovery.zig content_filter_resends
RefusalResends == 1   \* recovery.zig refusal_resends (2 tries total on chosen model)
MaxFallbacks == 3   \* recovery.zig max_refusal_fallbacks (5.6 -> 5.5 -> 5 -> 4.8)
CrashLoopAfter == 3   \* recovery.zig crash_loop_after
Budget == 2          \* transient failures before a budgeted host (`fx ask` or subagent) ends
Schedule == 2        \* a capped request's own waits (google_gemini.zig plan_unavailable_resend_waits_ms)

VARIABLES
    phase,          \* the request's phase inside the module
    status,         \* the status line ("none" while fx is not running)
    inflight,       \* a send is outstanding
    flowing,        \* the current send's response has started (`responding`)
    attempt,        \* sends for this request (saturating)
    sameFail,       \* consecutive counted failures (offline is not counted)
    lastSendWaited, \* the latest send came after a wait, a relaunch, the user, or a block
    savedInflight,  \* the saved record says a send is outstanding
    savedClean,     \* the saved record was written by `closing`
    hostCrashes,    \* abrupt deaths of the turn the host passes to `start`
    deaths,         \* world truth: abrupt deaths of the turn in any active phase
    cleanExit,      \* world truth: the last exit was SIGHUP or SIGTERM
    net,            \* world: is the network path up
    gateway,        \* world: ok | broken
    needUser,       \* world: sign-in or quota trouble only the user can fix
    faults,         \* disruptions injected so far
    alive,          \* the fx process is running
    cancelled,      \* the user pressed Esc or quit fx
    askedSignIn,    \* the module waits for a sign-in, so it resends now and then
    polling,        \* the send on the wire is such a resend (SignInPoll)
    unattended,     \* the host cannot ask the user (request_recovery.zig canAskUser)
    budgeted,       \* the host bounds transient retries (`fx ask` and its subagents)
    budgetUsed,     \* transient failures counted toward `Budget`
    capped,         \* the provider names its own waits for its 5xx (the Google AI Ultra plan)
    capUsed,        \* a capped request's 5xx failures in this process
    filterRun,      \* blocks in a row the module counted (its streak)
    blocked,        \* world: the content filter blocks the request's reply
    yielded,        \* 0; 1 while fx is down after stopping the request for its own restart; 2 once it continued
    dropped,        \* the rest of the request goes without its effort updates
    drops,          \* times this process dropped them (saturating at 2)
    refuses,        \* world: a fallback that refuses effort updates answers the request
    localFault,     \* world: fx itself fails a send before it leaves
    notSent,        \* the module waits for the person because fx could not send (`not_sent`)
    fbState,        \* refusal fallback state: off | armed | switched
    fbSwitches,     \* refusal fallback switches made in this process (saturating at MaxFallbacks + 1)
    chosenChanged,  \* whether a fallback switch changed the user's chosen model
    toolRuns,       \* tool executions for this request (saturating at 2; >1 under planted bug)
    picked          \* a model the person picked waits for the sign-in resend on the wire

\* Every variable but `picked`, which only PickDuringPoll and PickKept change.
requestVars == <<phase, status, inflight, flowing, attempt, sameFail, lastSendWaited,
          savedInflight, savedClean, hostCrashes, deaths, cleanExit, net,
          gateway, needUser, faults, alive, cancelled, askedSignIn, polling,
          unattended, budgeted, budgetUsed, capped, capUsed, filterRun, blocked, yielded,
          dropped, drops, refuses, localFault, notSent,
          fbState, fbSwitches, chosenChanged, toolRuns>>
vars == <<requestVars, picked>>

\* The variables only the content filter's steps change.
filterVars == <<unattended, filterRun, blocked>>
budgetVars == <<budgeted, budgetUsed, capped, capUsed>>
\* The variables only the effort update refusal's steps change.
updateVars == <<dropped, drops, refuses>>
\* The variables tracking one-turn refusal fallback.
fallbackVars == <<fbState, fbSwitches, chosenChanged, toolRuns>>

\* The send on the wire carries effort updates that the fallback refuses.
Refusing == refuses /\ ~dropped

TypeOK ==
    /\ phase \in Phases
    /\ status \in Statuses
    /\ inflight \in BOOLEAN
    /\ flowing \in BOOLEAN
    /\ attempt \in 0..MaxAttempt
    /\ sameFail \in 0..Ladder
    /\ lastSendWaited \in BOOLEAN
    /\ savedInflight \in BOOLEAN
    /\ savedClean \in BOOLEAN
    /\ hostCrashes \in 0..MaxFaults
    /\ deaths \in 0..MaxFaults
    /\ cleanExit \in BOOLEAN
    /\ net \in {"up", "down"}
    /\ gateway \in {"ok", "broken"}
    /\ needUser \in BOOLEAN
    /\ faults \in 0..MaxFaults
    /\ alive \in BOOLEAN
    /\ cancelled \in BOOLEAN
    /\ askedSignIn \in BOOLEAN
    /\ polling \in BOOLEAN
    /\ unattended \in BOOLEAN
    /\ budgeted \in BOOLEAN
    /\ (budgeted => unattended)
    /\ budgetUsed \in 0..Budget
    /\ capped \in BOOLEAN
    /\ capUsed \in 0..(Schedule + 2)
    /\ filterRun \in 0..(FilterResends + 1)
    /\ blocked \in BOOLEAN
    /\ yielded \in 0..2
    /\ dropped \in BOOLEAN
    /\ drops \in 0..2
    /\ refuses \in BOOLEAN
    /\ localFault \in BOOLEAN
    /\ notSent \in BOOLEAN
    /\ (notSent => phase = "need_user")
    /\ fbState \in {"off", "armed", "switched"}
    /\ (fbState = "armed" => blocked)
    /\ fbSwitches \in 0..(MaxFallbacks + 1)
    /\ (fbState \in {"off", "armed"} => fbSwitches = 0)
    /\ (fbState = "switched" => fbSwitches >= 1)
    /\ chosenChanged \in BOOLEAN
    /\ toolRuns \in 0..2
    /\ picked \in BOOLEAN
    /\ (picked => polling /\ inflight)

\* start(null): the plan is save, send .{}. Three host kinds: asking,
\* unattended without budget, and unattended with budget (`fx ask` and its subagents).
Init ==
    /\ phase = "working"
    /\ status = "clear"
    /\ inflight = TRUE
    /\ flowing = FALSE
    /\ attempt = 1
    /\ sameFail = 0
    /\ lastSendWaited = TRUE
    /\ savedInflight = TRUE
    /\ savedClean = FALSE
    /\ hostCrashes = 0
    /\ deaths = 0
    /\ cleanExit = FALSE
    /\ net = "up"
    /\ gateway = "ok"
    /\ needUser = FALSE
    /\ faults = 0
    /\ alive = TRUE
    /\ cancelled = FALSE
    /\ askedSignIn = FALSE
    /\ polling = FALSE
    /\ unattended \in BOOLEAN
    /\ budgeted \in (IF unattended THEN BOOLEAN ELSE {FALSE})
    /\ budgetUsed = 0
    \* The plan's waits, six seconds in all, fit any budget a host sets, so
    \* the cap ends a capped request first; the model leaves that pair out.
    /\ capped \in (IF budgeted THEN {FALSE} ELSE BOOLEAN)
    /\ capUsed = 0
    /\ filterRun = 0
    /\ blocked = FALSE
    /\ yielded = 0
    /\ dropped = FALSE
    /\ drops = 0
    /\ refuses = FALSE
    /\ localFault = FALSE
    /\ notSent = FALSE
    /\ fbState = "off"
    /\ fbSwitches = 0
    /\ chosenChanged = FALSE
    /\ toolRuns = 0
    /\ picked = FALSE

\* A model the person picked answers the failure of the resend on the wire.
PickAnswers == polling /\ picked /\ Bug # "pick_dropped"

\* A pick waits only while the resend it answers is on the wire: every step
\* that ends that resend, or fx, drops it. Each step of the request and the
\* world ends with it, after the variables it reads are set.
PickKept == picked' = (picked /\ alive' /\ polling' /\ inflight')

-----------------------------------------------------------------------------
(* Plan fragments. Each sets phase, status, inflight, flowing, attempt,    *)
(* lastSendWaited, savedInflight, askedSignIn, polling and notSent;        *)
(* callers fix                                                             *)
(* every other variable.                                                   *)

\* save, send, status. `waited` records whether time passed (or fx was
\* relaunched, or the user acted) since the previous failure. A block's
\* resend counts as waited too: a block is no transient failure, and no
\* wait changes what the filter decides (FilterBounded bounds it).
SendNow(waited) ==
    /\ phase' = "working"
    /\ inflight' = TRUE
    /\ flowing' = FALSE
    /\ attempt' = Min(attempt + 1, MaxAttempt)
    /\ lastSendWaited' = waited
    \* Planted defect send_without_save: a retry goes out without its save.
    /\ savedInflight' = IF Bug = "send_without_save" /\ attempt > 0
                           THEN savedInflight ELSE TRUE
    /\ status' = IF attempt + 1 > 1 THEN "retrying" ELSE "clear"
    /\ askedSignIn' = FALSE
    /\ polling' = FALSE
    /\ notSent' = FALSE

\* A failure of the given kind. "offline" does not count toward sameFail.
\* A sign-in wait's own resend that fails on the way, offline, dropped, or
\* on a broken gateway, waits for the sign-in again with its start kept
\* (recovery.zig onFailed), so fx opens no second sign-in. Planted defect
\* poll_drop_reasks: it waits as an ordinary retry instead, and the next
\* sign-in failure opens a second sign-in. A counted failure ends a run of
\* content-filter blocks, since the module's streak now counts its kind
\* (recovery.zig noteStreak); offline and a sign-in wait leave the run.
\* A model picked while a sign-in wait's own resend was on the wire answers
\* that resend's sign-in failure, which was the old model's: the request
\* goes out at once, and the pick starts the run of blocks over, as any
\* answer does (recovery.zig answerPolledPick). A failure on the way waits
\* as an ordinary one. Planted defect pick_dropped: the pick changes
\* nothing, so the request waits for the sign-in again, as fx did.
OnFail(kind) ==
    /\ polling' = FALSE
    /\ notSent' = FALSE
    /\ IF PickAnswers /\ kind = "need_user"
       THEN /\ SendNow(TRUE)
            /\ filterRun' = 0
            /\ fbState' = "off" /\ fbSwitches' = 0
            /\ UNCHANGED <<sameFail, budgetUsed, capUsed, chosenChanged, toolRuns>>
       ELSE IF kind = "need_user" \/ (polling /\ ~PickAnswers /\ Bug # "poll_drop_reasks")
       THEN /\ phase' = "need_user" /\ status' = "need_user"
            /\ inflight' = FALSE /\ flowing' = FALSE /\ savedInflight' = FALSE
            /\ askedSignIn' = TRUE
            /\ UNCHANGED <<attempt, sameFail, lastSendWaited, filterRun, budgetUsed, capUsed>>
            /\ UNCHANGED fallbackVars
       ELSE LET counted    == kind # "offline"
                nextFail   == IF counted THEN Min(sameFail + 1, Ladder) ELSE sameFail
                nextBudget == Min(budgetUsed + 1, Budget)
                scheduled  == (capped \/ Bug = "schedule_on_uncapped") /\ kind = "server"
                nextCap    == IF scheduled THEN Min(capUsed + 1, Schedule + 2) ELSE capUsed
            IN /\ sameFail' = nextFail
               /\ filterRun' = IF counted THEN 0 ELSE filterRun
               /\ askedSignIn' = FALSE
               /\ budgetUsed' = nextBudget
               /\ capUsed' = nextCap
               /\ IF PickAnswers
                     THEN fbState' = "off" /\ fbSwitches' = 0
                     ELSE UNCHANGED <<fbState, fbSwitches>>
               /\ UNCHANGED <<chosenChanged, toolRuns>>
               /\ IF Bug = "hot_retry"
                     \* Planted defect: resend at once, without waiting.
                     THEN SendNow(FALSE)
                  ELSE IF Bug = "stall_stop" /\ counted /\ nextFail >= Ladder
                     \* Planted defect: "kept failing at the same point".
                     THEN /\ phase' = "stopped" /\ status' = "stopped"
                          /\ inflight' = FALSE /\ flowing' = FALSE
                          /\ savedInflight' = FALSE
                          /\ UNCHANGED <<attempt, lastSendWaited>>
                  ELSE IF scheduled /\ Bug # "schedule_never_ends" /\ nextCap > Schedule
                     \* A capped request's failure after its last own wait ends
                     \* it with done_failed, on every host (recovery.zig
                     \* waitOnSchedule). Planted defects: schedule_never_ends
                     \* keeps waiting; schedule_on_uncapped caps every 5xx.
                     THEN /\ phase' = "done_failed" /\ status' = "failed"
                          /\ inflight' = FALSE /\ flowing' = FALSE
                          /\ savedInflight' = FALSE
                          /\ UNCHANGED <<attempt, lastSendWaited>>
                  ELSE IF (budgeted \/ Bug = "budget_on_unbudgeted") /\ Bug # "budget_never_ends" /\ nextBudget >= Budget
                     \* A budgeted host (`fx ask` or subagent) ends with done_failed once its
                     \* retry budget is spent. Planted defects:
                     \* budget_on_unbudgeted ends a non-budgeted host;
                     \* budget_never_ends keeps waiting forever.
                     THEN /\ phase' = "done_failed" /\ status' = "failed"
                          /\ inflight' = FALSE /\ flowing' = FALSE
                          /\ savedInflight' = FALSE
                          /\ UNCHANGED <<attempt, lastSendWaited>>
                  ELSE /\ phase' = "waiting" /\ status' = "waiting"
                       /\ inflight' = FALSE /\ flowing' = FALSE
                       /\ savedInflight' = FALSE
                       /\ UNCHANGED <<attempt, lastSendWaited>>

\* succeeded: status clear, finish(succeeded). Finishing deletes the record.
OnSuccess ==
    /\ phase' = "done_ok" /\ status' = "clear"
    /\ inflight' = FALSE /\ flowing' = FALSE /\ savedInflight' = FALSE
    /\ askedSignIn' = FALSE /\ polling' = FALSE /\ budgetUsed' = 0 /\ capUsed' = 0
    /\ notSent' = FALSE
    /\ fbState' = "off" /\ fbSwitches' = 0
    /\ UNCHANGED <<attempt, sameFail, lastSendWaited, filterRun, chosenChanged, toolRuns>>

-----------------------------------------------------------------------------
(* The request on the wire.                                                *)

\* `responding`: the first byte arrived, so any retry status clears, and a
\* sign-in resend that gets an answer no longer waits for a sign-in.
Responding ==
    /\ alive /\ phase = "working" /\ inflight /\ ~flowing /\ ~Refusing
    /\ flowing' = TRUE
    /\ status' = IF Bug = "frozen_status" THEN status ELSE "clear"
    /\ askedSignIn' = FALSE /\ polling' = FALSE
    /\ UNCHANGED <<phase, inflight, attempt, sameFail, lastSendWaited,
                   savedInflight, savedClean, hostCrashes, deaths, cleanExit,
                   net, gateway, needUser, faults, alive, cancelled>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* Planted defect handoff, the way fx was: `tick` after a resend has shown
\* its retry status for two seconds gives the line back to fx's thinking
\* row, so a retry on a slow link reads as "Thinking" while the model is
\* silent. RecoveryTimed.tla says when; RetryStaysUntilAnswer catches it.
HandOff ==
    /\ Bug = "handoff"
    /\ alive /\ phase = "working" /\ inflight /\ ~flowing /\ status = "retrying"
    /\ status' = "clear"
    /\ UNCHANGED <<phase, inflight, flowing, attempt, sameFail, lastSendWaited,
                   savedInflight, savedClean, hostCrashes, deaths, cleanExit,
                   net, gateway, needUser, faults, alive, cancelled,
                   askedSignIn, polling>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* The gateway answers according to the world. These failures follow from
\* conditions already counted as faults. A complete answer needs `responding`,
\* and a reply the filter blocks is Blocked instead.
Respond ==
    /\ alive /\ inflight
    /\ CASE net = "down"         -> OnFail("offline")
         [] needUser             -> OnFail("need_user")
         [] gateway = "broken"   -> OnFail("server")
         [] OTHER                -> flowing /\ ~blocked /\ OnSuccess
    /\ UNCHANGED <<savedClean, hostCrashes, deaths, cleanExit, net, gateway,
                   needUser, faults, alive, cancelled, unattended, blocked,
                   budgeted, capped>>
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED localFault
    /\ PickKept

\* The provider answers, and its content filter blocks the reply (`failed`
\* with content_filter). On every host the module resends at once while the
\* run of blocks is at most FilterResends long, and the next block needs the
\* user (recovery.zig resendAfterContentFilter). The run is the module's
\* streak, so a streak of another kind ends it, and the user's answer starts
\* it over (UserActs), so the blocks after that answer resend again. Planted
\* defects: filter_unbounded resends every block, and filter_asks_early
\* asks at the first block, as fx did before.
Blocked ==
    /\ alive /\ inflight /\ blocked
    /\ net = "up" /\ ~needUser /\ gateway = "ok"
    /\ LET run   == Min(filterRun + 1, FilterResends + 1)
           limit == IF Bug = "filter_asks_early" THEN 0 ELSE FilterResends
           needUserNext ==
               /\ phase' = "need_user" /\ status' = "need_user"
               /\ inflight' = FALSE /\ flowing' = FALSE
               /\ savedInflight' = FALSE
               /\ askedSignIn' = FALSE /\ polling' = FALSE
               /\ notSent' = FALSE
               /\ UNCHANGED <<attempt, lastSendWaited>>
           switchNext ==
               /\ SendNow(TRUE)
               /\ fbState' = "switched"
               /\ fbSwitches' = Min(fbSwitches + 1, MaxFallbacks + 1)
               /\ chosenChanged' = (chosenChanged \/ Bug = "fallback_mutates_choice")
               /\ toolRuns' = IF Bug = "fallback_replays_tool" THEN 2 ELSE toolRuns
       IN /\ filterRun' = IF PickAnswers THEN 0 ELSE run
          /\ sameFail' = 0
          \* A model picked during a sign-in resend answers its block.
          /\ IF PickAnswers
                THEN /\ SendNow(TRUE)
                     /\ fbState' = "off" /\ fbSwitches' = 0
                     /\ UNCHANGED <<chosenChanged, toolRuns>>
             ELSE IF fbState = "off"
                THEN /\ IF run <= limit \/ Bug = "filter_unbounded"
                           THEN SendNow(TRUE)
                           ELSE needUserNext
                     /\ UNCHANGED fallbackVars
             ELSE IF fbState = "armed"
                THEN IF run <= RefusalResends
                        THEN IF Bug = "fallback_skips_chosen_retry"
                                THEN switchNext
                                ELSE /\ SendNow(TRUE)
                                     /\ UNCHANGED fallbackVars
                        \* Early exhaust models starting at the end of the chain or no later model available.
                        ELSE \/ switchNext
                             \/ (needUserNext /\ UNCHANGED fallbackVars)
             ELSE IF fbSwitches < MaxFallbacks
                THEN IF Bug = "fallback_retries_next"
                        THEN /\ SendNow(TRUE)
                             /\ UNCHANGED fallbackVars
                        \* Early exhaust models remaining models unavailable or starting later in the chain.
                        ELSE \/ switchNext
                             \/ (needUserNext /\ UNCHANGED fallbackVars)
             ELSE IF Bug = "fallback_twice"
                THEN /\ SendNow(TRUE)
                     /\ fbSwitches' = Min(fbSwitches + 1, MaxFallbacks + 1)
                     /\ UNCHANGED <<fbState, chosenChanged, toolRuns>>
             ELSE IF Bug = "fallback_no_end"
                THEN /\ SendNow(TRUE)
                     /\ UNCHANGED fallbackVars
             ELSE /\ needUserNext
                  /\ UNCHANGED fallbackVars
    /\ UNCHANGED <<savedClean, hostCrashes, deaths, cleanExit, net, gateway,
                   needUser, faults, alive, cancelled, unattended, blocked>>
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED localFault
    /\ PickKept

\* A fresh transient disruption kills the in-flight send.
Drop ==
    /\ alive /\ inflight /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ OnFail("dropped")
    /\ UNCHANGED <<savedClean, hostCrashes, deaths, cleanExit, net, gateway,
                   needUser, alive, cancelled, unattended, blocked, budgeted, capped>>
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED localFault
    /\ PickKept

\* Planted defect: on a healthy world, the transport reports a dead pooled
\* connection instead of retrying it silently on a fresh one.
StaleSocket ==
    /\ Bug = "stale_socket"
    /\ alive /\ inflight
    /\ net = "up" /\ gateway = "ok" /\ ~needUser
    /\ OnFail("dropped")
    /\ UNCHANGED <<savedClean, hostCrashes, deaths, cleanExit, net, gateway,
                   needUser, faults, alive, cancelled, unattended, blocked,
                   budgeted, capped>>
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED localFault
    /\ PickKept

\* `tick` reaches the deadline: save, send, status retrying.
TimerFires ==
    /\ alive /\ phase = "waiting"
    /\ Bug # "no_wake"
    /\ SendNow(TRUE)
    /\ UNCHANGED <<sameFail, savedClean, hostCrashes, deaths, cleanExit, net,
                   gateway, needUser, faults, alive, cancelled>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    \* Planted defect updates_return: the send after a wait carries the
    \* updates again (recovery.zig sendNow forgets no_effort_updates).
    /\ dropped' = IF Bug = "updates_return" THEN FALSE ELSE dropped
    /\ UNCHANGED <<drops, refuses>>
    /\ UNCHANGED localFault
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* While the module waits for a sign-in, it resends after a long wait
\* (recovery.zig sign_in_poll_ms), or at once when the sign-in fx opened
\* closes without a new login (`sign_in_closed`): save, send, and keep the
\* sign-in status, so fx does not open another sign-in for this resend.
\* RecoveryTimed.tla says when. Planted defect poll_reopens: the resend
\* shows the retry status, and its failure then opens a second sign-in.
SignInPoll ==
    /\ alive /\ phase = "need_user" /\ askedSignIn
    /\ phase' = "working"
    /\ inflight' = TRUE
    /\ flowing' = FALSE
    /\ attempt' = Min(attempt + 1, MaxAttempt)
    /\ lastSendWaited' = TRUE
    /\ savedInflight' = TRUE
    /\ status' = IF Bug = "poll_reopens" THEN "retrying" ELSE "need_user"
    /\ polling' = TRUE
    /\ UNCHANGED <<askedSignIn, sameFail, savedClean, hostCrashes, deaths,
                   cleanExit, net, gateway, needUser, faults, alive, cancelled>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* The fallback refuses the send's effort updates (HTTP 400): fx reports
\* `failed` with rejected and updates_refused, and the module sends the
\* request again at once without them, naming the turn's own effort
\* (recovery.zig resendWithoutEffortUpdates). It is no transient failure,
\* and the request it sends is another one, so no wait comes first, as for
\* a compaction. The status shows the retry until fx's thinking row takes
\* the line back.
Refused ==
    /\ alive /\ inflight /\ ~flowing /\ Refusing
    /\ net = "up" /\ ~needUser /\ gateway = "ok"
    /\ dropped' = TRUE
    /\ drops' = Min(drops + 1, 2)
    /\ SendNow(TRUE)
    /\ UNCHANGED <<sameFail, savedClean, hostCrashes, deaths, cleanExit, net,
                   gateway, needUser, faults, alive, cancelled, refuses>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED localFault
    /\ UNCHANGED fallbackVars
    /\ PickKept

-----------------------------------------------------------------------------
(* The world.                                                              *)

NetDown ==
    /\ net = "up" /\ faults < MaxFaults
    /\ net' = "down" /\ faults' = faults + 1
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, gateway, needUser, alive, cancelled,
                   askedSignIn, polling>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

NetUp ==
    /\ net = "down"
    /\ net' = "up"
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, gateway, needUser, faults, alive,
                   cancelled, askedSignIn, polling>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

GatewayBreak ==
    /\ gateway = "ok" /\ faults < MaxFaults
    /\ gateway' = "broken" /\ faults' = faults + 1
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, needUser, alive, cancelled,
                   askedSignIn, polling>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

GatewayHeal ==
    /\ gateway = "broken"
    /\ gateway' = "ok"
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, needUser, faults, alive, cancelled,
                   askedSignIn, polling>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* Sign-in or quota trouble. On a host that cannot ask, the turn loop ends
\* the turn on it before the module hears, so only the other host has it.
NeedUserFault ==
    /\ ~needUser /\ ~unattended /\ faults < MaxFaults
    /\ needUser' = TRUE /\ faults' = faults + 1
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, alive, cancelled,
                   askedSignIn, polling>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* The trouble goes away without the user: the gateway stops refusing the
\* login, or another fx process signs in. Only a resend finds out.
TroubleClears ==
    /\ needUser
    /\ needUser' = FALSE
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, faults, alive, cancelled,
                   askedSignIn, polling>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* The content filter starts blocking the request's reply.
FilterFault ==
    /\ ~blocked /\ faults < MaxFaults
    /\ blocked' = TRUE /\ faults' = faults + 1
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, needUser, alive, cancelled,
                   askedSignIn, polling, unattended, filterRun>>
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* The filter lets a try through: it does not decide the same way every time.
\* Only a resend finds out.
FilterClears ==
    /\ blocked
    /\ blocked' = FALSE
    /\ fbState' = IF fbState = "armed" THEN "off" ELSE fbState
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, needUser, faults, alive,
                   cancelled, askedSignIn, polling, unattended, filterRun>>
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED <<fbSwitches, chosenChanged, toolRuns>>
    /\ PickKept

\* The content filter starts refusing an eligible request while its one-turn
\* fallback chain may apply. Distinct from RefusalFault below, which models
\* HTTP 400 effort-update refusals.
FallbackFault ==
    \* Only while alive and active: Relaunch/Continue clears fbState, and Terminal cannot run Blocked.
    /\ alive /\ phase \in Active
    /\ ~blocked /\ fbState = "off" /\ faults < MaxFaults
    /\ blocked' = TRUE /\ fbState' = "armed" /\ faults' = faults + 1
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, needUser, alive, cancelled,
                   askedSignIn, polling, unattended, filterRun>>
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED <<fbSwitches, chosenChanged, toolRuns>>
    /\ PickKept

\* The model's own provider fails, and the AI Gateway's fallback, which
\* takes no effort updates, answers the request in its place.
RefusalFault ==
    /\ ~refuses /\ faults < MaxFaults
    /\ refuses' = TRUE /\ faults' = faults + 1
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, needUser, alive, cancelled,
                   askedSignIn, polling, dropped, drops>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* The model's own provider answers again.
RefusalClears ==
    /\ refuses
    /\ refuses' = FALSE
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, needUser, faults, alive,
                   cancelled, askedSignIn, polling, dropped, drops>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* fx itself starts failing its sends before they leave, such as on a gateway
\* address it cannot use or a settings guard that holds every request. On a
\* host that cannot ask, the turn loop ends the turn on the error before the
\* module hears, as before, so only the other host has it.
LocalFault ==
    /\ ~localFault /\ ~unattended /\ faults < MaxFaults
    /\ localFault' = TRUE /\ faults' = faults + 1
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, needUser, alive, cancelled,
                   askedSignIn, polling, notSent>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* The cause goes away: the person fixed a setting, or a relaunch cleared
\* it. Only a send finds out.
LocalClears ==
    /\ localFault
    /\ localFault' = FALSE
    /\ UNCHANGED <<phase, status, inflight, flowing, attempt, sameFail,
                   lastSendWaited, savedInflight, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, needUser, faults, alive,
                   cancelled, askedSignIn, polling, notSent>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* The send fails in fx before it leaves (`failed` with not_sent). The host
\* waits for the person, in fx's words for why (recovery.zig askNotSent); a
\* sign-in wait's own resend waits for the sign-in again, as for any failure
\* on the way. Planted defect not_sent_ends: fx ends the turn on the error,
\* as it did before.
LocalFails ==
    /\ alive /\ inflight /\ ~flowing /\ localFault
    /\ IF Bug = "not_sent_ends"
          THEN /\ phase' = "done_failed" /\ status' = "failed"
               /\ inflight' = FALSE /\ flowing' = FALSE /\ savedInflight' = FALSE
               /\ askedSignIn' = FALSE /\ polling' = FALSE /\ notSent' = FALSE
               /\ UNCHANGED <<attempt, sameFail, lastSendWaited, filterRun, budgetUsed, capUsed>>
               /\ UNCHANGED fallbackVars
       \* A model picked during a sign-in resend answers it.
       ELSE IF PickAnswers
          THEN /\ SendNow(TRUE)
               /\ filterRun' = 0
               /\ fbState' = "off" /\ fbSwitches' = 0
               /\ UNCHANGED <<sameFail, budgetUsed, capUsed, chosenChanged, toolRuns>>
       ELSE IF polling
          THEN OnFail("dropped")
       ELSE /\ phase' = "need_user" /\ status' = "need_user"
            /\ inflight' = FALSE /\ flowing' = FALSE /\ savedInflight' = FALSE
            /\ askedSignIn' = FALSE /\ polling' = FALSE /\ notSent' = TRUE
            /\ UNCHANGED <<attempt, sameFail, lastSendWaited, filterRun, budgetUsed, capUsed>>
            /\ UNCHANGED fallbackVars
    /\ UNCHANGED <<savedClean, hostCrashes, deaths, cleanExit, net, gateway,
                   needUser, faults, alive, cancelled, unattended, blocked,
                   budgeted, capped, localFault>>
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ PickKept

-----------------------------------------------------------------------------
(* Process death and relaunch. The saved record survives; the in-flight    *)
(* send and the screen do not. Only a host that can ask resumes a request  *)
(* from its record; `fx acp` keeps one too, for the interactive app.       *)

\* A crash: no event reaches the module. Counts as an abrupt death in any
\* active phase (sending, waiting, or waiting for the user).
Crash ==
    /\ alive /\ ~unattended /\ phase \in Active /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ alive' = FALSE
    /\ cleanExit' = FALSE
    /\ deaths' = Min(deaths + 1, MaxFaults)
    /\ hostCrashes' = Min(hostCrashes + 1, MaxFaults)
    /\ inflight' = FALSE /\ flowing' = FALSE /\ status' = "none"
    /\ polling' = FALSE
    /\ UNCHANGED <<phase, attempt, sameFail, lastSendWaited, savedInflight,
                   savedClean, net, gateway, needUser, cancelled,
                   askedSignIn>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* SIGHUP or SIGTERM: fx sends `closing` and saves the plan before exiting.
\* A close does not count as an abrupt death. Planted defect no_closing:
\* the exit is not marked clean, and the host counts it as a crash.
Close ==
    /\ alive /\ ~unattended /\ phase \in Active /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ alive' = FALSE
    /\ cleanExit' = TRUE
    /\ savedClean' = IF Bug = "no_closing" THEN savedClean ELSE TRUE
    /\ hostCrashes' = IF Bug = "no_closing"
                         THEN Min(hostCrashes + 1, MaxFaults)
                         ELSE hostCrashes
    /\ inflight' = FALSE /\ flowing' = FALSE /\ status' = "none"
    /\ polling' = FALSE
    /\ UNCHANGED <<phase, attempt, sameFail, lastSendWaited, savedInflight,
                   deaths, net, gateway, needUser, cancelled,
                   askedSignIn>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* start(record, crashes). At CrashLoopAfter abrupt deaths, the module ends
\* the request as `crash_loop` before decoding, saving, or sending. Otherwise
\* a request that was waiting for the user keeps waiting; any other record
\* resends at once. Planted defect no_guard: the guard is off and the
\* request resumes forever.
Relaunch ==
    /\ ~alive /\ phase \in Active
    /\ yielded # 1
    /\ alive' = TRUE
    /\ savedClean' = FALSE
    /\ LET atGuard == hostCrashes >= CrashLoopAfter /\ Bug # "no_guard" IN
       IF atGuard
          THEN /\ phase' = "done_crash_loop" /\ status' = "clear"
               /\ inflight' = FALSE /\ flowing' = FALSE
               /\ savedInflight' = FALSE
               /\ askedSignIn' = FALSE /\ polling' = FALSE
               /\ notSent' = FALSE
               /\ UNCHANGED <<attempt, lastSendWaited>>
          \* A relaunch can clear what kept fx from sending, so a request
          \* that waited for that sends once (recovery.zig resumeFrom).
          \* Planted defect not_sent_relaunch_asks: it asks again, as any
          \* other saved question does.
          ELSE IF phase = "need_user" /\ notSent /\ Bug # "not_sent_relaunch_asks"
          THEN SendNow(TRUE)
          ELSE IF phase = "need_user"
          THEN /\ phase' = "need_user" /\ status' = "need_user"
               /\ inflight' = FALSE /\ flowing' = FALSE
               /\ savedInflight' = FALSE
               /\ polling' = FALSE
               /\ UNCHANGED <<attempt, lastSendWaited, askedSignIn, notSent>>
          ELSE SendNow(TRUE)
    /\ UNCHANGED <<sameFail, hostCrashes, deaths, cleanExit, net, gateway,
                   needUser, faults, cancelled>>
    /\ UNCHANGED localFault
    /\ UNCHANGED filterVars
    \* A resume starts a new process whose monotonic clock does not carry
    \* across processes (`recovery.zig` resumeFrom).
    /\ budgetUsed' = 0 /\ capUsed' = 0 /\ UNCHANGED <<budgeted, capped>>
    /\ UNCHANGED yielded
    \* The new process builds the request again, with its updates.
    /\ dropped' = FALSE /\ drops' = 0 /\ UNCHANGED refuses
    /\ fbState' = "off" /\ fbSwitches' = 0 /\ UNCHANGED <<chosenChanged, toolRuns>>
    /\ PickKept

\* fx stops the request for its own restart (Ctrl+G for an upgrade), at
\* the save right before a send (src/core/quiesce/quiesce.zig) or while waiting
\* between retries: it sends `closing`, so the record is clean, and exits before
\* the send leaves. A yield is not a fault: nothing went wrong in the world.
\* Once is enough for every rule below.
\* Like a close, it happens only in a host that keeps a record.
Yield ==
    /\ alive /\ ~unattended
    /\ (phase = "waiting" \/ (phase = "working" /\ inflight /\ ~flowing /\ ~polling))
    /\ yielded = 0
    /\ yielded' = 1
    /\ alive' = FALSE
    /\ cleanExit' = TRUE
    /\ savedClean' = TRUE
    /\ inflight' = FALSE /\ flowing' = FALSE /\ status' = "none"
    /\ UNCHANGED <<phase, attempt, sameFail, lastSendWaited, savedInflight,
                   hostCrashes, deaths, net, gateway, needUser, faults,
                   cancelled, askedSignIn, polling>>
    /\ UNCHANGED filterVars
    /\ budgetUsed' = 0 /\ capUsed' = 0 /\ UNCHANGED <<budgeted, capped>>
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* The new fx continues the stopped turn: start(record, crashes, continues).
\* At the guard, the module ends the request as `crash_loop`; otherwise a
\* saved question still applies, and any other send goes out as planned, with
\* the same attempt and nothing on the status line (recovery.zig
\* sendPlanned). Planted defect yield_retry_status: it resumes as a retry,
\* the way fx showed "Resuming the interrupted request" and "attempt 2".
Continue ==
    /\ ~alive /\ yielded = 1 /\ phase \in Active
    /\ yielded' = 2
    /\ alive' = TRUE
    /\ savedClean' = FALSE
    /\ LET atGuard == hostCrashes >= CrashLoopAfter /\ Bug # "no_guard" IN
       IF atGuard
          THEN /\ phase' = "done_crash_loop" /\ status' = "clear"
               /\ inflight' = FALSE /\ flowing' = FALSE
               /\ savedInflight' = FALSE
               /\ askedSignIn' = FALSE /\ polling' = FALSE
               /\ notSent' = FALSE
               /\ UNCHANGED <<attempt, lastSendWaited>>
          ELSE IF phase = "need_user"
          THEN /\ phase' = "need_user" /\ status' = "need_user"
               /\ inflight' = FALSE /\ flowing' = FALSE
               /\ savedInflight' = FALSE
               /\ askedSignIn' = FALSE /\ polling' = FALSE
               /\ UNCHANGED <<attempt, lastSendWaited, notSent>>
          ELSE IF Bug = "yield_retry_status"
          THEN SendNow(TRUE)
          ELSE /\ phase' = "working"
               /\ inflight' = TRUE /\ flowing' = FALSE
               /\ savedInflight' = TRUE
               /\ status' = "clear"
               /\ lastSendWaited' = TRUE
               /\ askedSignIn' = FALSE /\ polling' = FALSE
               /\ notSent' = FALSE
               /\ UNCHANGED attempt
    /\ UNCHANGED <<sameFail, hostCrashes, deaths, cleanExit, net, gateway,
                   needUser, faults, cancelled>>
    /\ UNCHANGED localFault
    /\ UNCHANGED filterVars
    /\ budgetUsed' = 0 /\ capUsed' = 0 /\ UNCHANGED <<budgeted, capped>>
    /\ dropped' = FALSE /\ drops' = 0 /\ UNCHANGED refuses
    /\ fbState' = "off" /\ fbSwitches' = 0 /\ UNCHANGED <<chosenChanged, toolRuns>>
    /\ PickKept

-----------------------------------------------------------------------------
(* The user, and fx's own end of a request nobody can answer.              *)

\* `user_cancel`: Esc, or quitting fx. The only way to end without success
\* on a host that can ask, other than the crash-loop guard.
UserCancels ==
    /\ alive /\ phase \in Active
    /\ phase' = "done_cancel" /\ status' = "clear" /\ cancelled' = TRUE
    /\ inflight' = FALSE /\ flowing' = FALSE /\ savedInflight' = FALSE
    /\ askedSignIn' = FALSE /\ polling' = FALSE
    /\ UNCHANGED <<attempt, sameFail, lastSendWaited, savedClean, hostCrashes,
                   deaths, cleanExit, net, gateway, needUser, faults, alive>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ notSent' = FALSE /\ UNCHANGED localFault
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* `user_continue`: Enter or a successful /login after fixing what was asked,
\* such as a rephrased request after a block. Only a host that can ask has a
\* user to answer; planted defect cannot_ask_resends resends on one that
\* cannot, as if it had. Answering a request's own question keeps the turn's
\* crash count, and starts the content filter's run of blocks over
\* (recovery.zig onUserContinue); planted defect filter_answer_keeps_count
\* keeps it, as fx did before, so a block after the answer asks at once.
UserActs ==
    /\ alive /\ (~unattended \/ Bug = "cannot_ask_resends") /\ phase = "need_user"
    /\ needUser' = FALSE
    /\ blocked' = FALSE
    /\ fbState' = IF fbState = "armed" THEN "off" ELSE fbState
    /\ filterRun' = IF Bug = "filter_answer_keeps_count" THEN filterRun ELSE 0
    /\ SendNow(TRUE)
    /\ UNCHANGED <<sameFail, savedClean, hostCrashes, deaths, cleanExit, net,
                   gateway, faults, alive, cancelled, unattended>>
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED localFault
    /\ UNCHANGED <<fbSwitches, chosenChanged, toolRuns>>
    /\ PickKept

\* `model_picked`: the person picks another model for the request while a
\* sign-in wait's own resend is on the wire. Only a host that can ask has a
\* picker. The pick waits for that resend's answer, which may already be
\* the good one (recovery.zig onAnswer); PickKept drops it with the resend.
PickDuringPoll ==
    /\ alive /\ ~unattended /\ polling /\ inflight /\ ~picked
    /\ picked' = TRUE
    /\ UNCHANGED requestVars

\* The request needs the user on a host that cannot ask, which happens only
\* after the content filter's last allowed block: fx ends the turn on its
\* own content-filter error, as it did before the resends
\* (orchestrator.zig), and that error replaces the module's question on the
\* status line. Such a host keeps no record.
HostEnds ==
    /\ alive /\ unattended /\ phase = "need_user"
    /\ phase' = "done_failed" /\ status' = "failed"
    /\ UNCHANGED <<inflight, flowing, attempt, sameFail, lastSendWaited,
                   savedInflight, savedClean, hostCrashes, deaths, cleanExit,
                   net, gateway, needUser, faults, alive, cancelled,
                   askedSignIn, polling>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED <<localFault, notSent>>
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* Planted defect asking_host_resends: a host that can ask resends a request
\* that waits for the user after a block without the user's answer.
HostResends ==
    /\ Bug = "asking_host_resends"
    /\ alive /\ ~unattended /\ phase = "need_user" /\ ~askedSignIn
    /\ SendNow(TRUE)
    /\ UNCHANGED <<sameFail, savedClean, hostCrashes, deaths, cleanExit, net,
                   gateway, needUser, faults, alive, cancelled>>
    /\ UNCHANGED filterVars
    /\ UNCHANGED budgetVars
    /\ UNCHANGED yielded
    /\ UNCHANGED updateVars
    /\ UNCHANGED localFault
    /\ UNCHANGED fallbackVars
    /\ PickKept

\* A finished request stays finished.
Finished ==
    /\ phase \in Terminal
    /\ UNCHANGED vars
    /\ UNCHANGED yielded

Next ==
    \/ Responding \/ HandOff \/ Respond \/ Blocked \/ Refused \/ Drop \/ StaleSocket
    \/ TimerFires \/ SignInPoll
    \/ NetDown \/ NetUp \/ GatewayBreak \/ GatewayHeal \/ NeedUserFault
    \/ TroubleClears \/ FilterFault \/ FilterClears \/ FallbackFault \/ RefusalFault \/ RefusalClears
    \/ LocalFault \/ LocalClears \/ LocalFails
    \/ Crash \/ Close \/ Relaunch \/ Yield \/ Continue
    \/ UserCancels \/ UserActs \/ PickDuringPoll \/ HostEnds \/ HostResends
    \/ Finished

\* Time passes, answers arrive, the world heals, fx gets relaunched, and the
\* user eventually does what was asked. Faults, deaths and Esc are never forced.
\* A sign-in wait's own resends take the request out of need_user now and
\* then, so the user's answer is strongly fair: a user who keeps being asked
\* answers at last. A filter that keeps blocking never clears by force.
Fairness ==
    /\ WF_vars(Responding) /\ WF_vars(Respond) /\ WF_vars(Blocked) /\ WF_vars(Refused)
    /\ WF_vars(TimerFires) /\ WF_vars(Relaunch) /\ WF_vars(Continue) /\ SF_vars(UserActs)
    /\ WF_vars(HostEnds) /\ WF_vars(LocalClears)
    /\ (~budgeted => (WF_vars(NetUp) /\ WF_vars(GatewayHeal)))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* The rules the module and fx keep together.                             *)

\* Only Esc, quitting, or the crash-loop guard ends a request without
\* success, except on a host that cannot ask, where fx ends one that needs
\* the user on its own error or when its retry budget is spent.
NeverGivesUp ==
    /\ phase # "stopped"
    /\ (phase = "done_cancel" => cancelled)
    /\ (phase = "done_failed" => unattended \/ capped)
    /\ (phase = "done_crash_loop" =>
           /\ ~inflight
           /\ hostCrashes >= CrashLoopAfter
           /\ (Bug # "no_closing" => deaths >= CrashLoopAfter))

\* Only a budgeted host, or a capped request past its own waits, ends on
\* transient failures before needing the user.
BudgetOnlyForBudgeted ==
    [][(~budgeted /\ ~capped /\ phase \in {"working", "waiting"}) => phase' # "done_failed"]_vars

\* A capped request sends again at most Schedule times after its 5xx
\* failures in one process: the next one ends it.
ScheduleEnds == capUsed <= Schedule + 1

\* Once disruptions stop (or on a budgeted host, even when failures never
\* stop), every request finishes.
Heals == <>(phase \in {"done_ok", "done_cancel", "done_failed", "done_crash_loop"})

\* A budgeted host's always-failing request ends.
BudgetEnds == budgeted => <>(phase \in {"done_ok", "done_cancel", "done_failed"})

\* A request drops its effort updates at most once in a process: every send
\* after the drop goes without them, so the fallback never refuses it again.
DropsUpdatesOnce == drops <= 1

\* On a world that never misbehaved, nothing alarming is shown.
NoFalseAlarm == (status \in Alarms) => faults > 0

\* The status says what is really happening. A retry status clears once
\* the answer flows. A resend with no retry status is the send a restart
\* stopped, which a continued turn makes as planned (Continue).
StatusHonest ==
    alive =>
        /\ (phase = "waiting" => status = "waiting")
        /\ (phase = "need_user" => status = "need_user")
        /\ (phase = "working" /\ inflight /\ ~flowing =>
                status \in IF polling THEN {"need_user"}
                           ELSE IF attempt > 1 THEN {"retrying", "clear"}
                           ELSE {"clear"})
        /\ (phase = "working" /\ flowing => status = "clear")

\* A resend's retry status stays on the line until its answer starts to
\* flow or the send ends, however long the model is silent first, so a
\* retry never reads as plain thinking (recovery.zig onTick).
RetryStaysUntilAnswer ==
    [][(/\ alive /\ phase = "working" /\ inflight /\ ~flowing /\ status = "retrying"
        /\ alive' /\ phase' = "working" /\ inflight' /\ ~flowing')
       => status' = "retrying"]_vars

\* After SIGHUP or SIGTERM, the request resumes without stopping or asking.
ResumesAfterClose ==
    [][(Relaunch /\ cleanExit /\ phase # "need_user")
         => (phase' = "working" /\ inflight')]_vars

\* At the guard (CrashLoopAfter abrupt deaths), a relaunch or continuation
\* ends the request as `done_crash_loop`, sends nothing after it, and never
\* opens a question for a crash or age.
CrashLoopStops ==
    [][(Relaunch \/ Continue) =>
         /\ (deaths >= CrashLoopAfter =>
                phase' = "done_crash_loop" /\ ~inflight' /\ ~savedInflight')
         /\ (phase # "need_user" => phase' # "need_user")]_vars

\* A retry after a transient failure always waits first.
NoHotRetry == lastSendWaited

\* A sign-in wait's own resend that fails on the way, for any reason, waits
\* for the sign-in again: one request opens one sign-in. A crash, an
\* answer, or Esc ends the resend another way, and so does a block, which is
\* an answer: the login worked, and the request asks about the block. A
\* model picked while the resend was on the wire is an answer too
\* (PickAnswersPoll).
PollKeepsSignIn ==
    [][(polling /\ ~picked /\ inflight /\ ~Blocked /\ alive' /\ ~inflight'
          /\ phase' \notin Terminal)
         => (phase' = "need_user" /\ askedSignIn')]_vars

\* A model picked while a sign-in wait's own resend was on the wire answers
\* that resend's failure, which was the old model's: the request never waits
\* for the person again for it, but sends at once, or waits only as after a
\* failure on the way (recovery.zig answerPolledPick).
PickAnswersPoll ==
    [][(polling /\ picked /\ alive' /\ ~inflight') => phase' # "need_user"]_vars

\* Every send comes with a save, so the record always knows
\* whether a send is outstanding.
SaveBeforeSend == alive => (savedInflight = inflight)

\* On every host, a block resends at once while fewer than FilterResends
\* blocks came before it in a row, so at most FilterResends resends follow
\* blocks in a row, and the next block needs the user. A block of a sign-in
\* resend that a model pick waits on is answered by that pick instead
\* (PickAnswersPoll).
FilterBounded ==
    [][(Blocked /\ ~PickAnswers /\ fbState = "off") =>
         IF filterRun < FilterResends
            THEN inflight' /\ filterRun' = filterRun + 1
            ELSE phase' = "need_user" /\ ~inflight']_vars

\* The user's answer starts the content filter's run of blocks over, so the
\* blocks after it get FilterResends resends again.
AnswerGivesResends == [][UserActs => filterRun' = 0]_vars

\* A host that can ask waits for the user: only the user's answer, Esc, or a
\* sign-in wait's own resend takes the request out of need_user.
AskingHostWaits ==
    [][(alive /\ ~unattended /\ phase = "need_user" /\ phase' # "need_user")
         => (UserActs \/ UserCancels \/ SignInPoll)]_vars

\* A host that cannot ask ends a request that needs the user, on fx's own
\* error or by Esc, and never sends it again (Heals says it does end).
CannotAskEnds ==
    [][(alive /\ unattended /\ phase = "need_user" /\ phase' # "need_user")
         => phase' \in {"done_failed", "done_cancel"}]_vars

\* A send fx itself could not make leaves the request waiting for the
\* person on a host that can ask: the turn does not end, and only the
\* person, Esc, or a relaunch sends it (AskingHostWaits covers the rest).
NotSentAsks ==
    [][(LocalFails /\ ~unattended /\ ~polling) => (phase' = "need_user" /\ notSent')]_vars

\* A relaunch sends such a request once by itself, without asking first,
\* unless the crash-loop guard ends it.
NotSentResendsOnRelaunch ==
    [][(Relaunch /\ phase = "need_user" /\ notSent /\ phase' # "done_crash_loop")
         => (phase' = "working" /\ inflight')]_vars

\* At most MaxFallbacks refusal-fallback switches occur in a turn (within one process).
FallbackOnce == fbSwitches <= MaxFallbacks

\* Switching for a refusal never changes the user's chosen model.
FallbackKeepsChoice == ~chosenChanged

\* Switching for a refusal never executes a tool twice.
FallbackNoDoubleTool == toolRuns <= 1

\* An eligible refusal resends at most RefusalResends times on the chosen model
\* before switching once or asking the user if no later model is available.
FallbackBounded ==
    [][(Blocked /\ ~PickAnswers /\ fbState = "armed") =>
         IF filterRun < RefusalResends
            THEN inflight' /\ filterRun' = filterRun + 1 /\ fbState' = "armed"
            ELSE (inflight' /\ fbState' = "switched" /\ fbSwitches' = 1)
                 \/ (phase' = "need_user" /\ ~inflight' /\ fbState' = "armed")]_vars

\* Each fallback model gets a single try: a refusal either advances to the next
\* fallback or needs the user when no remaining model is available.
FallbackSingleTry ==
    [][(Blocked /\ ~PickAnswers /\ fbState = "switched" /\ fbSwitches < MaxFallbacks) =>
         (inflight' /\ fbState' = "switched" /\ fbSwitches' = fbSwitches + 1)
         \/ (phase' = "need_user" /\ ~inflight' /\ fbState' = "switched" /\ fbSwitches' = fbSwitches)]_vars

\* Once MaxFallbacks switches have been spent, a further refusal needs the user
\* (and an unattended host ends via HostEnds).
FallbackEnds ==
    [][(Blocked /\ ~PickAnswers /\ fbState = "switched" /\ fbSwitches >= MaxFallbacks) =>
         phase' = "need_user" /\ ~inflight']_vars

=============================================================================
