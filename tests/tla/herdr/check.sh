#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
Reporter current-block Responsive
Reporter design-a -
Reporter design-b -
Reporter mutant-order Ordered
Reporter mutant-close ClosedBeforeRelease
Reporter mutant-wait Responsive
Reporter simulate-ideal simulate $sim
Reporter simulate-nonideal simulate $sim
EOF
