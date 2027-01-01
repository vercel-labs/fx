#!/bin/sh
# Model-check how a worker's event wakes the app's event loop
# (LoopWake.tla, src/core/agent/loop_wake.zig), and require each config's
# expected verdict.
#
#   loop-wake-design                       arm, read again, one byte per arm     -
#   loop-wake-today                        fx before it: no wake at all          EveryEventDrawn
#   loop-wake-mutant-recheck-before-arm    the queues read before the arm        EveryEventDrawn
#   loop-wake-mutant-no-recheck            no read after the arm                 EveryEventDrawn
#   loop-wake-mutant-wake-before-enqueue   the wake written before the event     EveryEventDrawn
#   loop-wake-mutant-always-wake           a byte for every event                OneWakePerArm
#   loop-wake-approval-today               fx before it: an approval neither     EveryEventDrawn
#                                          marks nor wakes
#   loop-wake-mutant-approval-no-mark      an approval wakes but sets no mark    EveryEventDrawn
#   loop-wake-mutant-approval-no-wake      an approval marks but never wakes     EveryEventDrawn
#   loop-wake-mutant-page-short-no-arm     the page polled for with no arm       PageNeverWaits
#
# Usage: ./check.sh [config ...]. TLC_WORKERS sets TLC's worker count.
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
LoopWake loop-wake-design - -deadlock
LoopWake loop-wake-today EveryEventDrawn -deadlock
LoopWake loop-wake-mutant-recheck-before-arm EveryEventDrawn -deadlock
LoopWake loop-wake-mutant-no-recheck EveryEventDrawn -deadlock
LoopWake loop-wake-mutant-wake-before-enqueue EveryEventDrawn -deadlock
LoopWake loop-wake-mutant-always-wake OneWakePerArm -deadlock
LoopWake loop-wake-approval-today EveryEventDrawn -deadlock
LoopWake loop-wake-mutant-approval-no-mark EveryEventDrawn -deadlock
LoopWake loop-wake-mutant-approval-no-wake EveryEventDrawn -deadlock
LoopWake loop-wake-mutant-page-short-no-arm PageNeverWaits -deadlock
VERDICTS
