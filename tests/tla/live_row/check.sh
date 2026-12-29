#!/bin/sh
# Model-check LiveRow, the two-row live and finished turn-status lifecycle,
# and require each config's expected verdict.
#
# design.cfg must pass all nine safety invariants and EventuallyFlushed.
# Each mutant-*.cfg plants one defect that its named property must reject:
#
#   drop-resume-transfer  ResumeProjection.install drops pending summary   NothingLost
#   double-write          flush writes without clearing pending once       WrittenAtMostOnce
#   drop-hidden-never     reconcile skips hidden report: "never" parent    EventuallyFlushed (temporal)
#   skip-begin-flush      next turn starts before flushing prior pending   BeforeNextTurn
#   leak-live-row         waiting_on stays shown while a turn is active    AtMostOneLiveRow
#   stuck-await-mon       restore misses defer when 0 monitors restart     EventuallyFlushed (temporal)
#   dup-footer            bottom right fails to subtract shown waits       OnePlaceOnly
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design mutant-double-write
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
LiveRow design -
LiveRow mutant-drop-resume-transfer NothingLost
LiveRow mutant-double-write WrittenAtMostOnce
LiveRow mutant-drop-hidden-never temporal
LiveRow mutant-skip-begin-flush BeforeNextTurn
LiveRow mutant-leak-live-row AtMostOneLiveRow
LiveRow mutant-stuck-await-mon temporal
LiveRow mutant-dup-footer OnePlaceOnly
VERDICTS
rm -f LiveRow_TTrace_*.tla LiveRow_TTrace_*.bin
