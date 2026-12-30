#!/bin/sh
# Model-check WorkerQueue, the queue between an agent's worker thread and the
# UI loop, and require each config's expected verdict.
#
# design-held.cfg and current-holds.cfg must pass. current-copy.cfg and
# current-scan.cfg show that today's give-back copies the backlog and each
# drain scans it again. limit-bounded.cfg shows that a take bounded to the
# budget decides drops from fewer events than today. mutant-append-back.cfg
# plants a give-back behind the newer events, and
# mutant-first-stop-drops-scan.cfg a drain that handles no event and gives
# back no scan. simulate-nonideal.cfg runs a
# longer backlog with a budget of one event; SIM_RUNS sets how many runs
# each simulation makes (default 20000).
#
# Run the real queue along the design: bun tests/tla/drivers/worker_queue/walk.ts
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOT
WorkerQueue design-held -
WorkerQueue current-holds -
WorkerQueue current-copy BoundedCopy
WorkerQueue current-scan BoundedScan
WorkerQueue limit-bounded SameDecisions
WorkerQueue mutant-append-back InOrder
WorkerQueue mutant-first-stop-drops-scan BoundedScan
WorkerQueue simulate-ideal simulate $sim
WorkerQueue simulate-nonideal simulate $sim
EOT
