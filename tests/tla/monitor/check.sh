#!/bin/sh
# Model-check how a monitor's output and end conditions reach the agent with
# TLC, and require each config's expected verdict.
#
# design.cfg is the chosen design and must pass. current-*.cfg show the rules
# the pre-change design broke. Each mutant-*.cfg plants one defect that its
# named rule must catch. simulate-*.cfg run random behaviors under ideal and
# congested conditions; SIM_RUNS sets how many (default 20000).
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design mutant-no-dedupe
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<VERDICTS
Monitor design -
Monitor current-no-until UntilEnds
Monitor current-no-cap EventCapHeld
Monitor current-bounded-delta FirstMatchKept
Monitor mutant-ignore-gap GapKept
Monitor mutant-wake-quiet NoQuietWake
Monitor mutant-wake-fragment NoQuietWake
Monitor mutant-no-dedupe NoRepeatWake
Monitor mutant-until-waits-gap UntilNotDelayed
Monitor mutant-until-deduped UntilEnds
Monitor mutant-until-gap-false UntilMatchesRealLine
Monitor mutant-until-skip-clipped UntilEnds
Monitor mutant-cancel-drops-match FirstMatchKept
Monitor mutant-overwrite-match FirstMatchKept
Monitor mutant-poll-double-log NoDoubleLogWrite
Monitor mutant-async-log-queue BackpressureBounded
Monitor mutant-log-err-silent LogFailureVisibleOnce
Monitor mutant-log-err-spam LogFailureVisibleOnce
Monitor mutant-cap-missed EventCapHeld
Monitor mutant-tie-wrong UntilWinsTie
Monitor mutant-stop-sends-end StopSilent
Monitor mutant-event-after-end EndIsLast
Monitor mutant-post-when-full QueueCapped
Monitor mutant-drop-final-on-full FinalNeverDropped
Monitor simulate-ideal simulate $sim
Monitor simulate-nonideal simulate $sim
MonitorRecords records-design -
MonitorRecords records-mutant-quit-deletes QuitKeepsRecord
MonitorRecords records-mutant-skip-flush QuitKeepsRecord
MonitorRecords records-mutant-keep-after-post NoDuplicateNote
MonitorRecords records-mutant-clear-on-load NoteNotLostBeforePost
MonitorRecords records-mutant-write-after-unlock NoConcurrentClobber
MonitorRecords records-simulate simulate $sim
MonitorSchedule schedule-design -
MonitorSchedule schedule-mutant-timeout-sets-baseline TimeoutNeverSetsBaseline
MonitorSchedule schedule-mutant-overlap-allowed NoOverlapAndNoReminderProcess
MonitorSchedule schedule-mutant-first-ok-emits FirstRunOkSilent
MonitorSchedule schedule-mutant-skip-policy-recheck NoRunAfterPolicyRevoked
MonitorSchedule schedule-mutant-drop-until-on-full NoDroppedTerminalOnQueueFull
MonitorSchedule schedule-mutant-burst-after-sleep SingleCatchUpAfterSleep
MonitorSchedule schedule-mutant-reminder-dedup ReminderNeverSuppressed
MonitorSchedule schedule-simulate simulate $sim
MonitorRecovery recovery-current SafeWorkRestoredOnReopen
MonitorRecovery recovery-design-a -
MonitorRecovery recovery-design-b -
MonitorRecovery recovery-mutant-launch-before-record PendingRecordedBeforeLaunch
MonitorRecovery recovery-mutant-ack-stop-before-durable StopConfirmedBeforeAck
MonitorRecovery recovery-mutant-a-clobber-on-fail FailedWriteKeepsLastValid
MonitorRecovery recovery-mutant-b-compact-drops-journal FailedWriteKeepsLastValid
MonitorRecovery recovery-mutant-b-journal-overflow StorageBounded
MonitorRecovery recovery-mutant-restart-unknown-inflight NoUnknownInFlightRestart
MonitorRecovery recovery-mutant-write-without-owner OneOwnerWrites
MonitorRecovery recovery-mutant-fork-restores ForkStartsClean
MonitorRecovery recovery-mutant-run-denied-or-uncertain DeniedOrUncertainPaused
MonitorRecovery recovery-mutant-legacy-auto-restore OldRecordsAsDataOnly
MonitorRecovery recovery-mutant-reminder-fires-on-restore RemindersAreQuiet
MonitorRecovery recovery-mutant-reopen-resumes-off PausedStoppedRemainOff
MonitorRecovery recovery-mutant-accept-stale-delivery NoDuplicateCheckOrEvent
MonitorRecovery recovery-mutant-duplicate-check SingleActiveRun
MonitorRecovery recovery-mutant-overdue-burst OverdueCoalesced
MonitorRecovery recovery-mutant-upgrade-during-busy AutoUpgradeSafe
MonitorRecovery recovery-mutant-upgrade-during-inflight AutoUpgradeSafe
MonitorRecovery recovery-mutant-upgrade-unsafe-stream AutoUpgradeSafe
MonitorRecovery recovery-mutant-approve-stale-resume ResumeOnlyWithAuthority
MonitorRecovery recovery-mutant-resume-on-caution ResumeOnlyWithAuthority
MonitorRecovery recovery-simulate-a-ideal simulate $sim
MonitorRecovery recovery-simulate-a-nonideal simulate $sim
MonitorRecovery recovery-simulate-b-ideal simulate $sim
MonitorRecovery recovery-simulate-b-nonideal simulate $sim
VERDICTS
