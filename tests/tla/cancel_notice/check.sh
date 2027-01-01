#!/bin/sh
# Model-check CancelNotice, how a cancel whose running rows said
# "Cancelling..." ends on the screen once its mark is kept, and require each
# config's expected verdict.
#
# design.cfg must pass. current.cfg shows fx before the fix, whose settle
# says Cancelled only on rows that still run, so a row that ended on its own
# first leaves the cancel unsaid. mutant-no-memory.cfg forgets that a row
# already showed the cancel and writes the turn's line too.
# mutant-line-now.cfg writes the line at the settle while the turn's rows
# still come. race-unknown-turn.cfg lets the notice name no turn, as when the
# cancel key read the turn after the worker had ended it, and the settle
# takes that for a turn whose end is on the screen. rows-turn.cfg names the
# turn of the rows Esc marks when the worker already ended that turn on its
# own, and so says Cancelled for a turn that completed.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<EOT
CancelNotice design -
CancelNotice current ShownAfterEnd
CancelNotice mutant-no-memory NoDoubleNotice
CancelNotice mutant-line-now LineLast
CancelNotice race-unknown-turn LineLast
CancelNotice rows-turn NoFalseCancel
EOT
