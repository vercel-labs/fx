#!/bin/sh
# Model-check the recovery module's model with TLC and require each config's
# expected verdict.
#
# recovery.cfg and recovery-deep.cfg are the correct module and must pass.
# Each recovery-mutation-*.cfg plants one defect, and the rule it names must
# catch it. Most are bugs fx has shipped:
#
#   stall-stop          stops a request after repeated quick failures      NeverGivesUp
#   no-wake             a wait whose deadline never fires                  Heals
#   stale-socket        a dead pooled connection shown as a failure        NoFalseAlarm
#   frozen-status       a retry warning left over a streaming answer       StatusHonest
#   no-closing          a closed window treated as a crash                 ResumesAfterClose
#   no-guard            a request that crashes fx resumes forever          CrashLoopStops
#   hot-retry           resending at once after a failure                  NoHotRetry
#   send-without-save   a retry sent without saving the record first       SaveBeforeSend
#   yield-retry-status  a continued turn shown as a retry ("attempt 2")    NoFalseAlarm
#   filter-unbounded    every blocked reply resent, without a bound        FilterBounded
#   filter-asks-early   the first blocked reply asks, with no resend       FilterBounded
#   cannot-ask-resends  fx ask resends a request that needs the user       CannotAskEnds
#   asking-host-resends the TUI resends without the user's answer          AskingHostWaits
#   filter-answer-keeps-count  the user's answer keeps the blocks' count  AnswerGivesResends
#   budget-on-unbudgeted  a non-budgeted host ends on the retry budget     BudgetOnlyForBudgeted
#   budget-never-ends   a budgeted host keeps retrying past its budget     BudgetEnds
#   schedule-never-ends a capped request keeps resending past its own
#                       waits                                              ScheduleEnds
#   schedule-on-uncapped  every 5xx ends on the provider's waits, on a
#                       host that can ask too                              NeverGivesUp
#   updates-return      a send after a wait carries the refused effort
#                       updates again                                      DropsUpdatesOnce
#   not-sent-ends       a send fx itself could not make ends the turn
#                       on a host that can ask                             NeverGivesUp
#   not-sent-relaunch-asks  a relaunch asks again instead of sending such
#                       a request once                                     NotSentResendsOnRelaunch
#   pick-dropped        a model picked during a sign-in wait's resend
#                       changes nothing when that resend fails             PickAnswersPoll
#   fallback-twice      a refusal fallback switches a second time in one turn  FallbackOnce
#   fallback-mutates-choice  a refusal fallback changes the chosen model   FallbackKeepsChoice
#   fallback-replays-tool    a refusal fallback executes a tool twice      FallbackNoDoubleTool
#   fallback-no-end     a refusal on the fallback model keeps resending    FallbackEnds
#   fallback-retries-next  a refusal on a fallback retries the same model  FallbackSingleTry
#   fallback-skips-chosen-retry  a first refusal skips retrying the chosen model  FallbackBounded
#
# RecoveryTimed.tla adds a discrete clock. recovery-timed.cfg must pass, and
# each of its mutations plants one defect:
#
#   unbounded-wait      a Retry-After past the 30-second cap               WaitBounded
#   frozen-countdown    the countdown stops changing every second          StatusFresh
#   handoff             a resend shown as plain thinking after two seconds RetryStaysUntilAnswer
#
# Resume.tla models the app around the module across process exits,
# including the restart Ctrl+G makes for an upgrade.
# resume.cfg and resume-deep.cfg are the design and must pass;
# resume-today.cfg is fx before it, which leaves an interrupted request for
# the user (AutoResumes). Each resume-mutation-*.cfg plants one defect:
#
#   no-closing          a closed window counted as a crash                 NoFalseCrash
#   no-clear            a finished request's record left behind            NoFalseCrash
#   send-before-save    a send on the wire before its record is saved      CrashLoopStops
#   reset-on-resume     a resumed request saves a fresh death count        CrashLoopStops
#   resume-answered     a turn whose final answer was saved sent again     DoneNeverResent
#   resume-cancelled    a turn the user cancelled sent again               CancelNeverResumes
#   no-lock             a second fx resuming a session another holds       OneWorker
#   yield-unclean       an upgrade's restart saved as a death              NoFalseCrash
#   yield-first         a turn stopped for a restart before it is logged   YieldContinues
#   yield-unsaved       a stop whose save failed, left as a clean stop     NoFalseCrash
#   note-turn           a resumed turn started as a new turn with no work  SameTurn
#   cancel-strands      a cancelled restart leaves a held turn stopped     HeldOnlyWhileRestartWaits
#   cancel-keeps-relaunch  a quit after a cancel relaunches                CancelledRestartStays
#   cancel-unsaved      a held turn sends with its clean record            CrashLoopStops
#   guard-asks          at the guard, the launch asks                      ResumeNeverAsks
#   no-guard            the turn continues whatever its count              CrashLoopStops
#   guard-late          the guard looks only at the first send, after a    CrashLoopStops
#                       steer hid the count or a saved answer was delivered
#   tool-death-uncounted  a death while tools run is not counted           CrashLoopStops
#   rerun-death-uncounted  the count reaches the log only after the rerun  CrashLoopStops
#   fail-open           a failed turn left open reads as a crash           NoFalseCrash
#   shows-cancelled-at-esc  Esc shows "Cancelled" before the mark is
#                       synced                                             ShownCancelKept
#   shows-cancelled-when-done  "Cancelled" once the worker is done, before
#                       its end is saved or the mark synced                ShownCancelKept
#   shows-cancelled-when-end-unsaved  "Cancelled" after the end's save
#                       failed, with no mark synced                        ShownCancelKept
#   tools-run-unsaved   a failed save of the tool calls still runs them    ToolsRunSaved
#   tools-run-unsaved-later  the same, only on a step after one that ran  ToolsRunSaved
#   quit-cancels-wait   a quit cancels a request that waits to be sent
#                       again, as fx did before                            QuitKeepsWait
#                       tools
#
# RestartWait.tla models one process's main loop against the workers it
# asks to stop, subagents included, for the restart, and the cancel, with
# the parent's messages to its subagents, which the host keeps for a busy
# one and refuses while the restart waits.
# restart-wait.cfg is the design and must pass, with its WaitEnds liveness;
# restart-wait-current.cfg is fx before the cancel, whose turn stops for good
# at its boundary (NoStopWhileCancellable); restart-wait-subagents-not-asked.cfg
# is fx before this change, which asks only the agents that are not
# subagents, so a subagent's turn passes its boundary while the restart waits
# (NoTurnPassesBoundaryWhileWaiting). Each restart-wait-mutation-*.cfg plants
# one defect:
#
#   hold-ignores-flag   a turn holds after a cancel cleared its request    HeldOnlyWhileRestartWaits
#   cancel-while-releasing  a cancel after the release strands a turn   NoStopWhileCancellable
#   release-early       the release closes the cancel while a turn runs    NoUncancellableWait
#   cancel-skips-subagents  a cancel leaves a held subagent held         HeldOnlyWhileRestartWaits
#   auto-ignores-draft  the automatic restart fires with a draft open      AutoRestartOnlyWhenIdle
#   screen-mail-ignored Ctrl+G skips a message waiting for the subagent on screen  NoMailLostAtExit
#   queue-skips-wait    a message admitted before Ctrl+G queues during the wait  NoMailLostAtExit
#   ctrlg-no-recheck    Ctrl+G waits for the turns though a message queued after its check  NoMailLostAtExit
#   steer-skips-ask     a busy subagent's worker takes a steered message after the ask  NoMailLostAtExit
#   recheck-skips-unregistered  Ctrl+G's check skips a message for a subagent the app does not list yet  NoMailLostAtExit
#   copied-ask          a subagent the app lists after Ctrl+G asked begins its turn unasked  NoTurnPassesBoundaryWhileWaiting
#   exit-skips-start    the restart exits while a subagent's start has not reached its worker  NoStartLostAtExit
#   begun-at-take       a start counts as begun before its worker took the turn, so a failed one is left at exit  NoStartLostAtExit
#
# restart-wait-host-admits.cfg has the host admit a message while the
# restart waits, and must pass: every worker reads the restart's stop
# request, so the worker the message reaches refuses it.
#
# The two restart-wait-simulate-*.cfg run random behaviors with and
# without faults.
#
# ChildResume.tla models how a subagent's work continues across a Ctrl+G
# restart or a close, such as a closed window. The child's turn yields and
# holds at a step boundary, or a close marks it at any time; the restart's
# exit leaves its work open and cancelled, a close leaves it open, and the
# next launch repairs what was left open, saves one continuation work that
# names the work it replaces, and delivers the owed reports that no later work
# replaces. childresume.cfg is the design without crashes and must pass, with
# its TaskReported liveness; childresume-crash.cfg is the design with crashes,
# and childresume-simulate.cfg runs random behaviors with crashes.
# childresume-current.cfg is fx before the continuation, which saves none, so
# the yielded turn is never resumed, and childresume-close-current.cfg is fx
# before a close's turn was continued, so the closed turn is never resumed
# (StoppedTurnKeptOpen for both). Each childresume-mutation-*.cfg plants one
# defect:
#
#   no-replaces       the continuation does not name the work it replaces   OneReport
#   reports-first     owed reports go out before the continuation is saved  NoReplacedReport
#   double            a second continuation for the same yielded turn       OneContinuation
#   start-in-open     the open starts the slot before the app is in place   BindReachesLoop
#
# HeadlessClose.tla models how `fx ask` and `fx acp` end on a signal, or
# on the end of the client's input, in the middle of a turn, with the
# closer's steps: the handler's take, the save, the mark of each open
# session under its lock, the stop of every process fx started, then the
# exit, and the host's claim on its own exit.
# headless-close-ask.cfg and headless-close-acp.cfg are the design and must
# pass. headless-close-acp-early-end.cfg is a witness: under the design a
# turn end can come between the close's save and its mark, and it stands
# (EarlyEndStands), so it must break NoEarlyEnd.
# headless-close-*-current-*.cfg are fx before it: `fx ask` cancels on
# SIGTERM (CloseResumes) and dies on SIGHUP with its send's record
# (NoFalseCrash); `fx acp` cancels on the end of its input (CloseResumes)
# and saves no record, so the crash guard never counts its deaths
# (KillCounts). headless-close-*-design-b.cfg are the smaller change, which
# each break one rule. Each headless-close-mutation-*.cfg plants one defect:
#
#   int-closes          fx ask's Ctrl+C closes instead of cancelling       InterruptCancels
#   close-skips-save    the closer ends fx without closeActive             NoFalseCrash
#   eof-cancels         fx acp's end of input still cancels the turn       CloseResumes
#   no-record           fx acp gets the closer but saves no record         KillCounts
#   no-latch            the turn sends and starts tools after the close's
#                       save                                               NoStepAfterClose
#   no-latch-crash      the same, and its send record counts the close as
#                       a death                                            NoFalseCrash
#   latch-skips-record-only  a request after the save writes no record
#                       but is still sent                                  NoStepAfterClose
#   replay-skips-hold   the request a refreshed sign-in sends again skips
#                       the hold                                           NoStepAfterClose
#   review-skips-hold   the safety review's request skips the hold         NoStepAfterClose
#   hook-skips-hold     the hooks before a send and before the tools run
#                       after the save                                     NoStepAfterClose
#   tool-send-skips-hold  a running tool's own lookup and connect skip the
#                       hold                                               NoStepAfterClose
#   late-end-skips-hold  a cancel after the save ends the turn the close
#                       left open                                          CloseResumes
#   check-then-lock     a turn end reads the closer's flag before it takes
#                       the session's lock, so it lands after the mark     NoStepAfterClose
#   failed-end-skips-check  the drop of a failed resumed continuation
#                       ignores the closer's flag                          CloseResumes
#   exit-checks-latch-only  the host's exit looks only at the save's
#                       latch, so a run that ends between the handler and
#                       the save ends fx itself                            OneEnd
#   eof-skips-claim     fx acp's end of input closes without the claim,
#                       so during a signal's close it ends fx with status 0 OneEnd
#   close-skips-stop    the close's stop reaches only the listed helper
#                       groups, so a running shell command outlives it     ToolsStopped
#   stopped-tool-saves  a command the close stopped returns, and its
#                       cancelled result is saved                          StoppedToolUnsaved
#   chain-skips-hold    only a step's first hook holds, so the next hook
#                       of a chain starts after the save                   NoStepAfterClose
#   close-ignores-cancel  a close saves a cancelled turn as closed      CloseKeepsCancel
#   ack-before-durable  fx says "cancelled" before the mark is synced     CancelKept
#   mark-not-synced     the mark is a plain line that is never synced     CancelKept
#   late-cancel-marks   the marker marks a turn whose cancel came after
#                       the close's save                                   LateCancelLoses
#   late-cancel-acked   a session/cancel request after the close was taken
#                       gets a success answer, though fx took no cancel    CancelKept
# headless-close-cancel-today.cfg is fx today, with no cancel mark: a close
# after a cancel saves the turn as closed (CloseKeepsCancel).
#   close-kills-launcher  the close's stop kills a terminal's launcher
#                       before the terminal's own stop, so its command can
#                       run on after fx ended                              StopsByKind
#   cancel-stops-process-entry  fx ask's Ctrl+C stops fx's own children,
#                       a terminal's launcher among them                   CancelScope
#   reserve-then-check  a start checks, then takes its slot later, so a
#                       child starts after the close's save                NoStepAfterClose
#   wait-skips-reserved  the close's wait skips a start that took its slot,
#                       so fx ends while it spawns                         ChildrenStopped
#
# SessionHold.tla splits two of those steps into the steps the session's
# code takes, with the closer's begin and its scan of the open sessions
# between them: Session.close, which marks its turn, leaves the closer's
# list, and only then reads whether the marks began, and a turn end that
# needs a blob, which Session.admit decides once before any line or blob
# lands. session-hold-close.cfg and session-hold-write.cfg are the design
# and must pass. session-hold-*-current.cfg are fx before it: the close read
# the marks before it left the list (NoEndAfterMark), and the write put the
# turn's start and its blob before it decided (RefusedWritesNothing). Each
# session-hold-mutation-*.cfg plants one defect:
#
#   leave-before-mark   the close leaves the list before its own mark, so a
#                       close that holds leaves no close mark      HeldIsMarked
#   admit-each-batch    the write decides again before its last batch
#                                                                  RefusedWritesNothing
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh recovery recovery-mutation-no-closing
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'EOF'
Recovery recovery -
Recovery recovery-deep -
Recovery recovery-mutation-stall-stop NeverGivesUp
Recovery recovery-mutation-no-wake temporal
Recovery recovery-mutation-stale-socket NoFalseAlarm
Recovery recovery-mutation-yield-retry-status NoFalseAlarm
Recovery recovery-mutation-frozen-status StatusHonest
Recovery recovery-mutation-no-closing ResumesAfterClose
Recovery recovery-mutation-no-guard CrashLoopStops
Recovery recovery-mutation-hot-retry NoHotRetry
Recovery recovery-mutation-send-without-save SaveBeforeSend
Recovery recovery-mutation-poll-reopens StatusHonest
Recovery recovery-mutation-poll-drop-reasks PollKeepsSignIn
Recovery recovery-mutation-filter-unbounded FilterBounded
Recovery recovery-mutation-filter-asks-early FilterBounded
Recovery recovery-mutation-cannot-ask-resends CannotAskEnds
Recovery recovery-mutation-asking-host-resends AskingHostWaits
Recovery recovery-mutation-filter-answer-keeps-count AnswerGivesResends
Recovery recovery-mutation-budget-on-unbudgeted BudgetOnlyForBudgeted
Recovery recovery-mutation-budget-never-ends temporal
Recovery recovery-mutation-schedule-never-ends ScheduleEnds
Recovery recovery-mutation-schedule-on-uncapped NeverGivesUp
Recovery recovery-mutation-updates-return DropsUpdatesOnce
Recovery recovery-mutation-not-sent-ends NeverGivesUp
Recovery recovery-mutation-not-sent-relaunch-asks NotSentResendsOnRelaunch
Recovery recovery-mutation-pick-dropped PickAnswersPoll
Recovery recovery-mutation-fallback-twice FallbackOnce
Recovery recovery-mutation-fallback-mutates-choice FallbackKeepsChoice
Recovery recovery-mutation-fallback-replays-tool FallbackNoDoubleTool
Recovery recovery-mutation-fallback-no-end FallbackEnds
Recovery recovery-mutation-fallback-retries-next FallbackSingleTry
Recovery recovery-mutation-fallback-skips-chosen-retry FallbackBounded
RecoveryTimed recovery-timed -
RecoveryTimed recovery-mutation-unbounded-wait WaitBounded
RecoveryTimed recovery-mutation-frozen-countdown StatusFresh
RecoveryTimed recovery-mutation-handoff RetryStaysUntilAnswer
RecoveryTimed recovery-mutation-poll-hot PollWaits
RecoveryTimed recovery-mutation-never-poll PollBounded
Resume resume -
Resume resume-deep -
Resume resume-today AutoResumes
Resume resume-mutation-no-closing NoFalseCrash
Resume resume-mutation-no-clear NoFalseCrash
Resume resume-mutation-send-before-save CrashLoopStops
Resume resume-mutation-reset-on-resume CrashLoopStops
Resume resume-mutation-resume-answered DoneNeverResent
Resume resume-mutation-resume-cancelled CancelNeverResumes
Resume resume-mutation-no-lock OneWorker -workers 1
Resume resume-mutation-yield-unclean NoFalseCrash
Resume resume-mutation-yield-first YieldContinues
Resume resume-mutation-yield-unsaved NoFalseCrash
Resume resume-mutation-note-turn SameTurn
Resume resume-mutation-cancel-strands HeldOnlyWhileRestartWaits
Resume resume-mutation-cancel-keeps-relaunch CancelledRestartStays
Resume resume-mutation-cancel-unsaved CrashLoopStops
Resume resume-mutation-guard-asks ResumeNeverAsks
Resume resume-mutation-no-guard CrashLoopStops
Resume resume-mutation-guard-late CrashLoopStops
Resume resume-mutation-tool-death-uncounted CrashLoopStops
Resume resume-mutation-rerun-death-uncounted CrashLoopStops
Resume resume-mutation-fail-open NoFalseCrash -workers 1
Resume resume-mutation-tools-run-unsaved ToolsRunSaved
Resume resume-mutation-tools-run-unsaved-later ToolsRunSaved
Resume resume-mutation-quit-cancels-wait QuitKeepsWait
Resume resume-cancel-today CloseKeepsCancel
Resume resume-mutation-close-ignores-cancel CloseKeepsCancel
Resume resume-mutation-shows-cancelled-at-esc ShownCancelKept
Resume resume-mutation-shows-cancelled-when-done ShownCancelKept
Resume resume-mutation-shows-cancelled-when-end-unsaved ShownCancelKept
RestartWait restart-wait -
RestartWait restart-wait-current NoStopWhileCancellable
RestartWait restart-wait-subagents-not-asked NoTurnPassesBoundaryWhileWaiting
RestartWait restart-wait-mutation-hold-ignores-flag HeldOnlyWhileRestartWaits
RestartWait restart-wait-mutation-cancel-while-releasing NoStopWhileCancellable
RestartWait restart-wait-idle -
RestartWait restart-wait-mutation-submit-keeps-asks IdleWaitHoldsNothing
RestartWait restart-wait-mutation-idle-exit-early ExitOnlyWhenStopped
RestartWait restart-wait-mutation-busy-ctrl-g-asks IdleWaitHoldsNothing
RestartWait restart-wait-mutation-release-early NoUncancellableWait
RestartWait restart-wait-mutation-cancel-skips-subagents HeldOnlyWhileRestartWaits
RestartWait restart-wait-mutation-auto-ignores-draft AutoRestartOnlyWhenIdle
RestartWait restart-wait-mutation-screen-mail-ignored NoMailLostAtExit
RestartWait restart-wait-host-admits -
RestartWait restart-wait-mutation-queue-skips-wait NoMailLostAtExit
RestartWait restart-wait-mutation-ctrlg-no-recheck NoMailLostAtExit
RestartWait restart-wait-mutation-steer-skips-ask NoMailLostAtExit
RestartWait restart-wait-mutation-recheck-skips-unregistered NoMailLostAtExit
RestartWait restart-wait-mutation-copied-ask NoTurnPassesBoundaryWhileWaiting
RestartWait restart-wait-mutation-exit-skips-start NoStartLostAtExit
RestartWait restart-wait-mutation-begun-at-take NoStartLostAtExit
RestartWait restart-wait-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
RestartWait restart-wait-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
ChildResume childresume -
ChildResume childresume-crash -
ChildResume childresume-current StoppedTurnKeptOpen
ChildResume childresume-close-current StoppedTurnKeptOpen
ChildResume childresume-mutation-no-replaces OneReport
ChildResume childresume-mutation-reports-first NoReplacedReport
ChildResume childresume-mutation-double OneContinuation
ChildResume childresume-mutation-start-in-open BindReachesLoop
ChildResume childresume-simulate simulate -simulate num=20000 -depth 40 -seed 1
HeadlessClose headless-close-ask -
HeadlessClose headless-close-acp -
HeadlessClose headless-close-acp-early-end NoEarlyEnd
HeadlessClose headless-close-ask-current-term CloseResumes
HeadlessClose headless-close-ask-current-hup NoFalseCrash
HeadlessClose headless-close-acp-current-eof CloseResumes
HeadlessClose headless-close-acp-current-kill KillCounts
HeadlessClose headless-close-ask-design-b CloseResumes
HeadlessClose headless-close-acp-design-b KillCounts
HeadlessClose headless-close-mutation-int-closes InterruptCancels
HeadlessClose headless-close-mutation-close-skips-save NoFalseCrash
HeadlessClose headless-close-mutation-eof-cancels CloseResumes
HeadlessClose headless-close-mutation-no-record KillCounts
HeadlessClose headless-close-mutation-no-latch NoStepAfterClose
HeadlessClose headless-close-mutation-no-latch-crash NoFalseCrash
HeadlessClose headless-close-mutation-latch-skips-record-only NoStepAfterClose
HeadlessClose headless-close-mutation-replay-skips-hold NoStepAfterClose
HeadlessClose headless-close-mutation-review-skips-hold NoStepAfterClose
HeadlessClose headless-close-mutation-hook-skips-hold NoStepAfterClose
HeadlessClose headless-close-mutation-tool-send-skips-hold NoStepAfterClose
HeadlessClose headless-close-mutation-late-end-skips-hold CloseResumes
HeadlessClose headless-close-mutation-check-then-lock NoStepAfterClose
HeadlessClose headless-close-mutation-failed-end-skips-check CloseResumes
HeadlessClose headless-close-mutation-exit-checks-latch-only OneEnd
HeadlessClose headless-close-mutation-eof-skips-claim OneEnd
HeadlessClose headless-close-mutation-close-skips-stop ToolsStopped
HeadlessClose headless-close-mutation-stopped-tool-saves StoppedToolUnsaved
HeadlessClose headless-close-mutation-chain-skips-hold NoStepAfterClose
HeadlessClose headless-close-cancel-today CloseKeepsCancel
HeadlessClose headless-close-mutation-close-ignores-cancel CloseKeepsCancel
HeadlessClose headless-close-mutation-ack-before-durable CancelKept
HeadlessClose headless-close-mutation-mark-not-synced CancelKept
HeadlessClose headless-close-mutation-late-cancel-marks LateCancelLoses
HeadlessClose headless-close-mutation-late-cancel-acked CancelKept
HeadlessClose headless-close-mutation-close-kills-launcher StopsByKind
HeadlessClose headless-close-mutation-cancel-stops-process-entry CancelScope
HeadlessClose headless-close-mutation-reserve-then-check NoStepAfterClose
HeadlessClose headless-close-mutation-wait-skips-reserved ChildrenStopped
SessionHold session-hold-close -
SessionHold session-hold-write -
SessionHold session-hold-close-current NoEndAfterMark
SessionHold session-hold-write-current RefusedWritesNothing
SessionHold session-hold-mutation-leave-before-mark HeldIsMarked
SessionHold session-hold-mutation-admit-each-batch RefusedWritesNothing
ModelRecovery model-recovery - -deadlock -coverage 1
ModelRecovery model-recovery-current ModelPickResumesMissingModel -deadlock
ModelRecovery model-recovery-mutation-ordinary-resends OrdinaryRejectedWaits -deadlock
ModelRecovery model-recovery-mutation-unknown-resends UnknownNeverResends -deadlock
ModelRecovery model-recovery-mutation-same-model OnlyDifferentValidModel -deadlock
ModelRecovery model-recovery-mutation-replays-tool NoToolReplay -deadlock
ModelRecovery model-recovery-mutation-stale-pick NoStaleOrCancelledSend -deadlock
ModelRecovery model-recovery-mutation-cross-team SameAccountAndTeam -deadlock
ModelRecovery model-recovery-mutation-double-send OneSendPerPick -deadlock
ModelRecovery model-recovery-mutation-new-turn SameTurnNoExtraTurn -deadlock
ModelRecovery model-recovery-mutation-subagent-blocked SubagentPreserved -deadlock
ModelRecovery model-recovery-witness-progress NoFullProgress -deadlock
ModelRecovery model-recovery-mutation-drops-early-pick NoStrandedPick -deadlock
ModelRecovery model-recovery-witness-early-claim NoEarlyClaimSent -deadlock
ModelRecovery model-recovery-simulate simulate -deadlock -simulate num=20000 -depth 20 -seed 1
EOF
