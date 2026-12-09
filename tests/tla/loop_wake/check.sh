#!/bin/sh
# Model-check how a worker's event wakes the app's event loop
# (LoopWake.tla, src/core/agent/loop_wake.zig), and require each config's
# expected verdict.
#
#   loop-wake-design                       the flag cleared before the drain    -
#   loop-wake-mutant-clear-after-drain     the flag cleared after the drain     EveryEventDrawn
#   loop-wake-mutant-wake-before-enqueue   the wake written before the event    EveryEventDrawn
#   loop-wake-today                        fx before it: no wake at all         EveryEventDrawn
#
# Usage: ./check.sh [config ...]. TLC_WORKERS sets TLC's worker count.
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
LoopWake loop-wake-design - -deadlock
LoopWake loop-wake-mutant-clear-after-drain EveryEventDrawn -deadlock
LoopWake loop-wake-mutant-wake-before-enqueue EveryEventDrawn -deadlock
LoopWake loop-wake-today EveryEventDrawn -deadlock
VERDICTS
