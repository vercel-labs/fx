#!/bin/sh
# Model-check the durable libfx protocol models (sdk/durable/) with TLC.
# Every spec must pass. Resumption-each and Resumption-moved hold resume
# notice rules that are wrong, and each must break the
# property named on its line.
#
# Every spec is bounded (MaxEvents, MaxCrashes, finite sets), so terminal
# states are expected at the bound; -deadlock keeps TLC from reporting them.
#
# Usage:
#   ./check.sh                    # every spec
#   ./check.sh Journal Fencing    # selected specs
#   ./mutants.py                  # every planted bug must be caught
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'EOF'
Journal Journal - -deadlock
ToolReplay ToolReplay - -deadlock
ParallelBatch ParallelBatch - -deadlock
Fencing Fencing - -deadlock
Inbox Inbox - -deadlock
Resumption Resumption - -deadlock
Resumption Resumption-each AtMostOneNotice -deadlock
Resumption Resumption-moved SavedOnlyGrows -deadlock
SnapshotTail SnapshotTail - -deadlock
EOF
