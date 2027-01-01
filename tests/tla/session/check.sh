#!/bin/sh
# Model-check ShellSession, the session the interactive app has open and what
# `/status` and the exit line say about it (D90), and require each config's
# expected verdict.
#
# holds.cfg must pass. Each witness-*.cfg must be violated, which shows the
# state it names is reachable, so the properties are not vacuous there. Each
# mutant-*.cfg plants one bug that its property must catch. simulate.cfg runs
# random behaviors with more ids and turns; SIM_RUNS sets how many (default
# 20000).
#
# TurnStream models how an agent turn streams into the session log and
# commits, and how each tool result keeps the time it was made.
# stream-holds.cfg must pass with every edge case on: results that lost their
# stamp, compaction, recovery from a checkpoint, and faults. stream-before-
# safe.cfg must pass for fx before results kept their stamps, and
# stream-before-reparses.cfg shows that design reparsed streamed pieces. Each
# stream-mutant-*.cfg plants one bug that its property must catch, and each
# stream-witness-*.cfg must be violated. stream-simulate*.cfg run random
# behaviors with more calls and rebuilds. stream-continue.cfg must pass with
# Ctrl+G yields, crashes and closed windows, and their continuations on; each stream-continue-mutant-*.cfg
# plants one read-back bug, and each stream-continue-witness-*.cfg must be
# violated. With failed commits on, fx may give up a continuation, and the
# stopped turn must read back as it stopped (StoppedReadsBack).
#
# SessionWrite models how a session's writes list the compactor's records
# (D50) when they run on more than one thread. session-write.cfg must pass
# with one write at a time and failed appends on. session-write-today*.cfg
# show fx before the write lock: the second clear panics, a clear can drop a
# record no batch listed, and two batches list the same record. Each
# session-write-mutant-*.cfg plants one bug that its property must catch,
# and each session-write-witness-*.cfg must be violated.
#
# LiveSessions models `fx sessions --live`: a scan that tries each session's
# writer lock without waiting while other fx processes open, hold, crash,
# and close sessions, and that lists each live session's subagents from its
# log, with openers whose retry sleeps can last longer than they asked.
# live-holds.cfg checks one session exhaustively and must pass;
# live-simulate.cfg runs random behaviors with two sessions, three processes,
# and two subagents. Each live-witness-*.cfg must be violated, and each
# live-mutant-*.cfg plants one bug that its property must catch.
#
# AcceptedInput models accepted user prompts across crashes, restarts,
# withdrawals, and session switches for fx before the fix ("current"), the
# landed Design A2 (log records + atomic batch of normal item and delivered
# marker, restoring to composer before writing withdrawn), and rejected
# designs A (single-line carrier item) and B (atomic pending file + carrier
# item). accepted-current-survives shows fx before the fix loses accepted
# prompts on a crash; accepted-design-a, accepted-design-a2, and
# accepted-design-b must pass; the seven accepted-mutant-* configs must fail on
# their planted bugs; accepted-simulate-ideal and accepted-simulate-nonideal
# run random behaviors. accepted-design-a2 and accepted-simulate-nonideal
# also fail delivery writes partway, which fx cuts back.
# accepted-current-failed-write shows that fx before the cut back restores a
# delivered prompt to the composer, so Enter sends it twice;
# accepted-mutant-a2-cut-back-full-only, which cuts back only on a full
# disk, must fail. Pass `accepted` to run only the AcceptedInput checks.
#
# HistoryReadBack models the history fx sends live and the one a reload
# reads, after any mix of compaction, crash, continuation, give-up, and a
# turn fx drops. readback-current-* show fx before this design loses or
# brings back a stopped turn's steps on reload, after a give-up, after a
# request that failed in a turn fx dropped, or after a compaction inside
# such a turn. readback-design-a, readback-design-a-replay, and
# readback-design-b must pass; readback-design-a-by-number, which also names
# the continued turn in the marker, reaches the same states as
# readback-design-a-replay, and readback-mutant-a-number-only shows the
# number alone fixes nothing. readback-design-a-rewrite adds a write that
# reads back changed and writes the continuation's log turn again; it must
# pass, and readback-mutant-a-one-turn, which looks for the give-up only in
# the compaction line's own turn, must fail. readback-design-a-summaries and
# readback-design-a-summaries-rewrite also check DetailInLogOrder, the
# listing of every turn and summary in log order, and must pass;
# readback-mutant-a-hold-unflushed and readback-mutant-a-inner-sinks plant
# fx's two old summary rules and must fail it. readback-restated shows a give-up written as a
# new compaction line fails under the old replay. Each other
# readback-mutant-* plants one bug its property must catch, and each
# readback-witness-* must be violated. readback-late-fifo adds a finished
# turn's commit that lands after the next turn began, with a compaction in
# that turn saved after the commit, as fx's main loop orders them; it must
# pass LiveIsReload and ReadsWhole. readback-late-compact-first saves the
# compaction first and must fail LiveIsReload, and the one-line owner gate
# in commitCompaction must fail ReadsWhole (readback-late-owner-gate) and
# LiveIsReload (readback-late-owner-gate-reload); readback-witness-late-copy
# shows fifo reaches a compaction after a late copy. Pass `readback` to run
# only these.
#
# GiveBack models a prompt fx gives back to the composer after the model
# answered nothing: one log write drops the turn and keeps the prompt as an
# unsent input, and the log withdraws it once the draft file names it.
# giveback-design must pass. giveback-today is fx before the change, which
# kept the turn as well, so a resend carried the prompt twice. Each
# giveback-mutant-* plants one bug that its property must catch.
# giveback-send-window lets a crash come between a send and the draft write
# that follows it, which can bring the sent text back: a known gap that it
# must show. Pass `giveback` to run only these.
#
# Run the real binary along the models and have TLC check every run:
#   bun test ../drivers/session/
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

if [ "$#" -gt 0 ]; then
    expanded=""
    for arg in "$@"; do
        if [ "$arg" = "readback" ]; then
            expanded="$expanded readback-current-pre-cut readback-current-multi-hop readback-design-a readback-design-b readback-restated readback-mutant-a-no-pre-cut readback-mutant-a-log-number readback-mutant-a-no-pending readback-mutant-b-no-pre-cut readback-current-idle-compact readback-a-idle-compact readback-current-failed-request readback-design-a-replay readback-design-a-by-number readback-current-compact-in-dropped readback-mutant-a-pieces-only readback-mutant-a-number-only readback-witness-failed-request readback-witness-multi-hop-cut readback-witness-pre-cut readback-witness-copy-cut readback-witness-stale readback-witness-retry readback-design-a-rewrite readback-mutant-a-one-turn readback-design-a-summaries readback-design-a-summaries-rewrite readback-mutant-a-hold-unflushed readback-mutant-a-inner-sinks readback-late-fifo readback-late-compact-first readback-late-owner-gate readback-late-owner-gate-reload readback-witness-late-copy readback-simulate-ideal readback-simulate-nonideal"
        elif [ "$arg" = "giveback" ]; then
            expanded="$expanded giveback-design giveback-today giveback-send-window giveback-mutant-withdraw-early giveback-mutant-draft-unnamed giveback-mutant-draft-unnamed-clear giveback-mutant-two-writes"
        elif [ "$arg" = "accepted" ]; then
            expanded="$expanded accepted-current-survives accepted-design-a accepted-design-a2 accepted-design-b accepted-mutant-a-two-lines accepted-mutant-a-show-before-write accepted-mutant-b-no-dedupe accepted-mutant-a-withdraw-after-drop accepted-mutant-a2-marker-later accepted-mutant-a2-withdraw-before-composer accepted-current-failed-write accepted-mutant-a2-cut-back-full-only accepted-simulate-ideal accepted-simulate-nonideal"
        else
            expanded="$expanded $arg"
        fi
    done
    # shellcheck disable=SC2086
    set -- $expanded
fi

sim="-simulate num=${SIM_RUNS:-20000} -depth 40 -seed 1"
sim_accepted="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
KeyedInputReceipt keyed-input-receipt -
KeyedInputReceipt keyed-input-receipt-forgotten OneReceiptPerKey
ShellSession holds -
ShellSession witness-saved-empty-status NoSavedEmptyStatus
ShellSession witness-unsaved-status NoUnsavedStatus
ShellSession witness-storeless-status NoStorelessStatus
ShellSession witness-empty-exit-line NoEmptyExitLine
ShellSession witness-resume-after-crash NoResumeAfterCrash
ShellSession mutant-saved-by-turns StatusUnsavedIsAbsent
ShellSession mutant-saved-on-open StatusSavedIsOnDisk
ShellSession mutant-exit-by-turns ExitAgreesWithStatus
ShellSession mutant-status-launch-id StatusNamesOpenSession
ShellSession mutant-keep-pristine DiscardedNeverSaved
ShellSession mutant-reuse-id NewIdsAreFresh
ShellSession mutant-fork-held ForkOnDisk
ShellSession mutant-drop-on-switch SavedStaysSaved
ShellSession simulate simulate $sim
TurnStream stream-holds -
TurnStream stream-before-safe -
TurnStream stream-before-reparses NoReparseOfStamped
TurnStream stream-mutant-lose-on-recover StampIsBirth
TurnStream stream-mutant-share-stamp StampIsOwn
TurnStream stream-mutant-bytes-only SupersedeExplained
TurnStream stream-mutant-loose-compare CommitIsFinal
TurnStream stream-mutant-mix CommitIsFinal
TurnStream stream-mutant-prefix-only CommitIsFinal
TurnStream stream-mutant-cut-view LogKeepsCutResults
TurnStream stream-mutant-copy-whole CopyHoldsView
TurnStream stream-mutant-continue-stale StaleTurnNeverContinues
TurnStream stream-witness-supersede NeverSuperseded
TurnStream stream-witness-commit NeverCommittedWhole
TurnStream stream-witness-compaction NeverCommittedAfterCut
TurnStream stream-witness-recovery NeverCommittedAfterRecovery
TurnStream stream-witness-missed-path MissedPathsNeverParse
TurnStream stream-witness-failed-commit NeverCommittedAfterFailure
TurnStream stream-witness-cut-copy NeverCopiedAfterCut
TurnStream stream-simulate simulate $sim
TurnStream stream-simulate-before simulate $sim
TurnStream stream-continue -
TurnStream stream-continue-mutant-copies ReadsEachPieceOnce
TurnStream stream-continue-mutant-reader-drops ReadsNoneLost
TurnStream stream-continue-mutant-reader-drops-crashed ReadsNoneLost
TurnStream stream-continue-witness-extends NeverExtends
TurnStream stream-continue-witness-copy NeverCopiedAfterYield
TurnStream stream-continue-witness-give-up NeverGivenUp
TurnStream stream-continue-mutant-keeps-given-up StoppedReadsBack
TurnStream stream-continue-simulate simulate $sim
SessionWrite session-write -
SessionWrite session-write-today NoStaleRemoval
SessionWrite session-write-today-loss ClearedWereListed
SessionWrite session-write-today-twice ListedOnce
SessionWrite session-write-mutant-unlock-after-take NoStaleRemoval
SessionWrite session-write-mutant-clear-all ClearedWereListed
SessionWrite session-write-mutant-clear-on-failure ClearedWereListed
SessionWrite session-write-witness-added-during-write NeverAddedDuringWrite
SessionWrite session-write-witness-waits NeverWaitsBehindDue
SessionWrite session-write-witness-relisted NeverRelistedAfterFailure
LiveSessions live-holds -
LiveSessions live-witness-stale NoStaleListing
LiveSessions live-witness-idle-parent NoWorkingChildOfIdle
LiveSessions live-witness-open-fails-on-scan NoOpenFailsOnScan
LiveSessions live-mutant-inverted-probe ProbeSound
LiveSessions live-mutant-probe-keeps-lock ScanHoldsOneTry
LiveSessions live-mutant-closed-child AgentsAsLogged
LiveSessions live-mutant-parent-state AgentsAsLogged
LiveSessions live-mutant-recent-is-live ProbeSound
LiveSessions live-mutant-counts-sleeps WaitEndsAtBudget
LiveSessions live-simulate simulate -simulate num=${SIM_RUNS:-20000} -depth 60 -seed 1
AcceptedInput accepted-current-survives AcceptedSurvives
AcceptedInput accepted-design-a -
AcceptedInput accepted-design-a2 -
AcceptedInput accepted-design-b -
AcceptedInput accepted-mutant-a-two-lines NeverDeliveredTwice
AcceptedInput accepted-mutant-a-show-before-write AcceptedSurvives
AcceptedInput accepted-mutant-b-no-dedupe NeverDeliveredTwice
AcceptedInput accepted-mutant-a-withdraw-after-drop WithdrawnStaysGone
AcceptedInput accepted-mutant-a2-marker-later DeliveredNeverRestored
AcceptedInput accepted-mutant-a2-withdraw-before-composer AcceptedSurvives
AcceptedInput accepted-current-failed-write DeliveredNeverRestored
AcceptedInput accepted-mutant-a2-cut-back-full-only DeliveredNeverRestored
AcceptedInput accepted-simulate-ideal simulate $sim_accepted
AcceptedInput accepted-simulate-nonideal simulate $sim_accepted
GiveBack giveback-design -
GiveBack giveback-today NoDoubleInstruction
GiveBack giveback-send-window NoDoubleInstruction
GiveBack giveback-mutant-withdraw-early NoLoss
GiveBack giveback-mutant-draft-unnamed OnceAfterReopen
GiveBack giveback-mutant-draft-unnamed-clear NotResurrected
GiveBack giveback-mutant-two-writes NoLoss
HistoryReadBack readback-current-pre-cut LiveIsReload
HistoryReadBack readback-current-multi-hop LiveIsReload
HistoryReadBack readback-design-a -
HistoryReadBack readback-design-b -
HistoryReadBack readback-restated LiveIsReload
HistoryReadBack readback-mutant-a-no-pre-cut LiveIsReload
HistoryReadBack readback-mutant-a-log-number LiveIsReload
HistoryReadBack readback-mutant-a-no-pending LiveIsReload
HistoryReadBack readback-mutant-b-no-pre-cut GiveUpKeepsStopped
HistoryReadBack readback-current-idle-compact LiveIsReload
HistoryReadBack readback-a-idle-compact -
HistoryReadBack readback-current-failed-request LiveIsReload
HistoryReadBack readback-design-a-replay -
HistoryReadBack readback-design-a-by-number -
HistoryReadBack readback-current-compact-in-dropped LiveIsReload
HistoryReadBack readback-mutant-a-pieces-only LiveIsReload
HistoryReadBack readback-mutant-a-number-only LiveIsReload
HistoryReadBack readback-design-a-rewrite -
HistoryReadBack readback-mutant-a-one-turn LiveIsReload
HistoryReadBack readback-design-a-summaries -
HistoryReadBack readback-late-fifo -
HistoryReadBack readback-late-compact-first LiveIsReload
HistoryReadBack readback-late-owner-gate ReadsWhole
HistoryReadBack readback-late-owner-gate-reload LiveIsReload
HistoryReadBack readback-witness-late-copy NeverCompactAfterLateCopy
HistoryReadBack readback-design-a-summaries-rewrite -
HistoryReadBack readback-mutant-a-hold-unflushed DetailInLogOrder
HistoryReadBack readback-mutant-a-inner-sinks DetailInLogOrder
HistoryReadBack readback-witness-failed-request NeverContinuedAfterDrop
HistoryReadBack readback-witness-multi-hop-cut NeverGiveUpMultiHopCut
HistoryReadBack readback-witness-pre-cut NeverGiveUpPreCut
HistoryReadBack readback-witness-copy-cut NeverGiveUpCopyCut
HistoryReadBack readback-witness-stale NeverStale
HistoryReadBack readback-witness-retry NeverRetriedAfterGiveUp
HistoryReadBack readback-simulate-ideal simulate $sim
HistoryReadBack readback-simulate-nonideal simulate $sim
EOF
