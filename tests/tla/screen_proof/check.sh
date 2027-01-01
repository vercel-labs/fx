#!/bin/sh
# Model-check ScreenProof: what fx may believe about the terminal's screen
# when it plans a frame. The design-* configs must pass; current and
# current-layout show today's kept screen facts breaking scrollback, and
# each mutant-* plants one bug ScrollbackOrdered must catch.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<CHECKS
ScreenProof design-a -
ScreenProof design-b -
ScreenProof design-a-small -
ScreenProof design-a-shadow-faults -
ScreenProof mutant-trust-stale-shadow ScrollbackOrdered
ScreenProof current ScrollbackOrdered
ScreenProof current-layout ScrollbackOrdered
ScreenProof mutant-derive-by-identity ScrollbackOrdered
ScreenProof mutant-kept-stale ScrollbackOrdered
ScreenProof simulate-ideal simulate $sim
ScreenProof simulate-nonideal simulate $sim
CHECKS
