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
MonitorRecords records-mutant-clear-on-load QuitKeepsRecord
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
MonitorRecovery recovery-current RunningRestartedOnReopen
MonitorRecovery recovery-design -
MonitorRecovery recovery-mutant-launch-before-record PendingRecordedBeforeLaunch
MonitorRecovery recovery-mutant-ack-stop-before-durable StopConfirmedBeforeAck
MonitorRecovery recovery-mutant-clobber-on-fail FailedWriteKeepsLastValid
MonitorRecovery recovery-mutant-write-without-owner OneOwnerWrites
MonitorRecovery recovery-mutant-fork-restores ForkStartsClean
MonitorRecovery recovery-mutant-run-denied DeniedOrPlacementPaused
MonitorRecovery recovery-mutant-restore-changed-placement DeniedOrPlacementPaused
MonitorRecovery recovery-mutant-hold-interrupted RunningRestartedOnReopen
MonitorRecovery recovery-mutant-resume-asks HoldOnlyForDenyOrPlacement
MonitorRecovery recovery-mutant-unreadable-rewritten UnreadableKeptUntouched
MonitorRecovery recovery-mutant-restore-unapproved OnlyApprovedRuns
MonitorRecovery recovery-mutant-unapproved-rewritten UnreadableKeptUntouched
MonitorRecovery recovery-mutant-legacy-restores LegacyNeverStarts
MonitorRecovery recovery-mutant-agent-resume-approves ApprovedOnlyByStartOrPerson
MonitorRecovery recovery-mutant-replace-approved ReplaceOnlyHeldCopy
MonitorRecovery recovery-mutant-reminder-fires-on-restore RemindersAreQuiet
MonitorRecovery recovery-mutant-reopen-resumes-off PausedStoppedRemainOff
MonitorRecovery recovery-mutant-accept-stale-delivery NoDuplicateCheckOrEvent
MonitorRecovery recovery-mutant-duplicate-check SingleActiveRun
MonitorRecovery recovery-mutant-overdue-burst OverdueCoalesced
MonitorRecovery recovery-simulate-ideal simulate $sim
MonitorRecovery recovery-simulate-nonideal simulate $sim
VERDICTS
