#!/bin/sh
# Model-checks the order Ctrl+O shows a turn in, live and after a resume
# (FullDetailOrder.tla), how a turn saves its call records beside its
# steering so every write only adds to the end (FullDetailLog.tla), and how
# a failed call names the try that retried it, live and after a resume, even
# one after a crash (RetryRows.tla), with TLC: the design passes, and each
# planted bug is caught by the invariant named next to it. ../README.md
# lists the requirements.
#
# Usage:
#   ./check.sh                    # every config
#   ./check.sh PinTop NeverSaved  # selected configs
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_find
tlc_verdicts "$@" <<'CHECKS'
FullDetailOrder FullDetailOrder -
FullDetailOrder PinTop PromptFirst
FullDetailOrder NeverSaved ReplayMatchesSaved
FullDetailOrder SavedAtCommit ReplayMatchesSaved
FullDetailOrder NoFailureSplit ReplayMatchesSaved
FullDetailOrder FailedTextAbove ReplayMatchesSaved
FullDetailOrder RowsAfterCancel ReplayMatchesSaved
FullDetailOrder TailOnly ReplayMatchesSaved
FullDetailOrder NoticeAboveEnd NoticeAfterEnd
FullDetailLog FullDetailLog -
FullDetailLog RecordsAfterSteering AppendOnly
RetryRows RetryRows -
RetryRows RetryShowAtFailure LiveMatchesReplay
RetryRows RetryStaleStamp RetryIsTrue
RetryRows RetryUnstampedCancel LiveMatchesReplay
RetryRows RetryNoSendItem CrashKeepsLive
RetryRows RetryShowBeforeSave CrashKeepsLive
RetryRows RetryPeekAtCompaction LiveMatchesReplay
CHECKS
