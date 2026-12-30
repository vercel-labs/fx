#!/bin/sh
# Model-check ActivityRow, what the activity row says from Enter until a turn
# ends, and require each config's expected verdict.
#
# design-a and design-b must pass. current-holds lists what origin/main keeps;
# each other current-*.cfg shows a rule that origin/main breaks. Each
# mutant-*.cfg plants a bug in a design that its rule must catch;
# mutant-a-no-burst-hold is also fx before the burst hold, whose row said
# Working between two calls. The
# simulate-*.cfg configs run random behaviors of design A in ideal and
# non-ideal conditions; SIM_RUNS sets how many (default 20000).
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOT
ActivityRow design-a -
ActivityRow design-b -
ActivityRow current-holds -
ActivityRow current-dot NoBareDot
ActivityRow current-starting NoStartingWord
ActivityRow current-thinking ThinkingNeedsReason
ActivityRow mutant-a-admit-thinking ThinkingNeedsReason
ActivityRow mutant-a-settle-on-thinking StartWaitEnds
ActivityRow mutant-a-no-start-event ThinkingOnSignal
ActivityRow mutant-a-steer-thinking ThinkingNeedsReason
ActivityRow mutant-b-no-thought-guard NoEmptyThought
ActivityRow mutant-b-no-metric-guard FirstOutputAgrees
ActivityRow mutant-a-no-burst-hold NoWorkingInBurst
ActivityRow simulate-ideal simulate $sim
ActivityRow simulate-nonideal simulate $sim
EOT
